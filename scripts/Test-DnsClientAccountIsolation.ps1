param(
    [Parameter(Mandatory = $true)]
    [string] $ProbePath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$createdUsers = [System.Collections.Generic.List[string]]::new()
$createdSids = [System.Collections.Generic.List[string]]::new()
$credentials = @{}
$startedProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$serverProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$cleanupErrors = [System.Collections.Generic.List[string]]::new()
$diagnosticProcesses = [System.Collections.Generic.List[object]]::new()
$tempRoot = $null
$tempRootCreated = $false
$dnsSnapshotBefore = $null
$dnsSnapshotCaptured = $false
$failed = $false
$runnerTempPath = $null
$runnerTempPrefix = $null
$phase = 'preflight'

function Get-SafeExceptionCategory {
    param([Parameter(Mandatory = $true)][Exception] $Exception)
    switch ($Exception.GetType().Name) {
        'SocketException' { 'socket' }
        'Win32Exception' { 'win32' }
        'UnauthorizedAccessException' { 'access_denied' }
        'IOException' { 'io' }
        'CommandNotFoundException' { 'command_unavailable' }
        'ParameterBindingException' { 'parameter_binding' }
        'InvalidOperationException' { 'invalid_operation' }
        'ArgumentException' { 'invalid_argument' }
        default { 'unexpected' }
    }
}

function Get-SafeProbeCategory {
    param([string] $Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return 'no_output' }
    try { $lines = [IO.File]::ReadAllLines($Path) }
    catch { return 'unavailable' }
    if ($lines.Count -eq 0) { return 'none' }
    if ($lines.Count -ne 1) { return 'unrecognized' }
    if ($lines[0] -match '^DNSCLIENT-PROBE-FAIL category=(dnsapi_status|socket|access_denied|dnsapi_missing|architecture|invalid_dns_reply|invalid_argument|io|unexpected)(?:;dns_status=(-?\d+);query_status=(-?\d+))?$') {
        if ($Matches[1] -eq 'dnsapi_status') {
            return "dnsapi_status($($Matches[2]),$($Matches[3]))"
        }
        return $Matches[1]
    }
    'unrecognized'
}

function Write-SafeFailureDiagnostics {
    param(
        [Parameter(Mandatory = $true)][string] $FailedPhase,
        [Parameter(Mandatory = $true)][Exception] $Exception
    )

    $category = Get-SafeExceptionCategory -Exception $Exception
    Write-Host "DIAG phase=$FailedPhase category=$category"
    foreach ($item in $diagnosticProcesses) {
        $state = 'not_started'
        $exitCode = 'na'
        if ($item.Process) {
            try {
                $item.Process.Refresh()
                if ($item.Process.HasExited) {
                    $state = 'exited'
                    $exitCode = [string]$item.Process.ExitCode
                }
                else { $state = 'running' }
            }
            catch { $state = 'status_unavailable' }
        }

        $stdoutLines = 'not_read'
        $received = 'not_read'
        $probeCategory = 'not_collected'
        if ($state -eq 'exited') {
            if ($item.Stdout -and (Test-Path -LiteralPath $item.Stdout -PathType Leaf)) {
                try { $stdoutLines = [IO.File]::ReadAllLines($item.Stdout).Count } catch { $stdoutLines = 'unavailable' }
            }
            if ($item.Log -and (Test-Path -LiteralPath $item.Log -PathType Leaf)) {
                try { $received = [IO.File]::ReadAllLines($item.Log).Count } catch { $received = 'unavailable' }
            }
            if ($item.Role.StartsWith('client_', [StringComparison]::Ordinal)) {
                $probeCategory = Get-SafeProbeCategory -Path $item.Stderr
            }
        }
        Write-Host "DIAG process=$($item.Role) state=$state exit=$exitCode stdout_lines=$stdoutLines stderr_category=$probeCategory received_count=$received"
    }
}

function Get-DnsAdapterSnapshot {
    $state = @(
        Get-DnsClientServerAddress -ErrorAction Stop |
            Sort-Object InterfaceIndex, AddressFamily |
            ForEach-Object {
                [pscustomobject]@{
                    InterfaceIndex = [int]$_.InterfaceIndex
                    InterfaceAlias = [string]$_.InterfaceAlias
                    AddressFamily = [string]$_.AddressFamily
                    ServerAddresses = @($_.ServerAddresses | ForEach-Object { [string]$_ })
                }
            }
    )
    ConvertTo-Json -InputObject $state -Depth 5 -Compress
}

function New-TemporaryPassword {
    $bytes = [byte[]]::new(32)
    [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    try { return ('Aa9!' + [Convert]::ToBase64String($bytes)) }
    finally { [Array]::Clear($bytes, 0, $bytes.Length) }
}

function ConvertTo-ProcessArgument {
    param([Parameter(Mandatory = $true)][string] $Value)
    '"' + $Value.Replace('"', '\"') + '"'
}

function Start-ProbeProcess {
    param(
        [Parameter(Mandatory = $true)][string] $FilePath,
        [Parameter(Mandatory = $true)][string[]] $Arguments,
        [Parameter(Mandatory = $true)][string] $StdoutPath,
        [Parameter(Mandatory = $true)][string] $StderrPath,
        [PSCredential] $Credential
    )

    $argumentLine = ($Arguments | ForEach-Object { ConvertTo-ProcessArgument ([string]$_) }) -join ' '
    $options = @{
        FilePath = $FilePath
        ArgumentList = $argumentLine
        WindowStyle = 'Hidden'
        RedirectStandardOutput = $StdoutPath
        RedirectStandardError = $StderrPath
        PassThru = $true
        ErrorAction = 'Stop'
    }
    if ($Credential) { $options.Credential = $Credential }
    Start-Process @options
}

function Wait-ForProcesses {
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.Generic.List[System.Diagnostics.Process]] $Processes,
        [int] $TimeoutSeconds = 45
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $running = @()
        foreach ($process in $Processes) {
            try {
                $process.Refresh()
                if (-not $process.HasExited) { $running += $process }
            }
            catch { throw 'No se pudo comprobar el estado de un proceso DNS de prueba.' }
        }
        if ($running.Count -eq 0) { return }
        Start-Sleep -Milliseconds 200
    }

    foreach ($process in $Processes) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
        }
        catch { }
    }
    throw 'Un proceso DNS de prueba excedió el tiempo permitido.'
}

try {
    $phase = 'runner_guard'
    if ($env:GITHUB_ACTIONS -ne 'true' -or
        $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
        [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
        throw 'Esta prueba solo se ejecuta en un runner Windows hospedado y descartable de GitHub.'
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'El runner debe tener permisos para crear cuentas locales temporales.'
    }

    $phase = 'probe_path'
    $resolvedProbe = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $ProbePath -ErrorAction Stop).Path)
    $runnerTempPath = [IO.Path]::GetFullPath($env:RUNNER_TEMP)
    $runnerTempPrefix = $runnerTempPath.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
    if (-not $resolvedProbe.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolvedProbe) -ine 'DnsClientIsolationProbe.exe') {
        throw 'El ejecutable de prueba no está en la carpeta temporal esperada.'
    }

    $phase = 'dns_snapshot_before'
    $dnsSnapshotBefore = Get-DnsAdapterSnapshot
    $dnsSnapshotCaptured = $true

    $phase = 'temp_workspace'
    $runId = [Guid]::NewGuid().ToString('N')
    $tempRoot = [IO.Path]::GetFullPath((Join-Path $runnerTempPath "nextdns-dnsclient-isolation-$runId"))
    if (-not $tempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        (Test-Path -LiteralPath $tempRoot)) {
        throw 'No se pudo reservar una carpeta temporal exclusiva.'
    }
    New-Item -ItemType Directory -Path $tempRoot -ErrorAction Stop | Out-Null
    $tempRootCreated = $true

    $phase = 'create_accounts'
    $suffix = $runId.Substring(0, 10)
    $userNames = @("ndci1_$suffix", "ndci2_$suffix")
    $labels = @('A', 'B')
    $serverAddresses = @('127.0.0.2', '127.0.0.3')
    $sentinelAddresses = @('192.0.2.11', '192.0.2.22')
    $localUsersGroup = Get-LocalGroup | Where-Object { $_.SID.Value -eq 'S-1-5-32-545' } | Select-Object -First 1
    if (-not $localUsersGroup) { throw 'No se encontró el grupo local estándar de usuarios.' }

    foreach ($index in 0..1) {
        $userName = $userNames[$index]
        $passwordText = New-TemporaryPassword
        $securePassword = ConvertTo-SecureString -String $passwordText -AsPlainText -Force
        try {
            $user = New-LocalUser -Name $userName -Password $securePassword -AccountNeverExpires `
                -PasswordNeverExpires -UserMayNotChangePassword -Description 'Ephemeral loopback DNS Client isolation probe'
            $createdUsers.Add($userName)
            $createdSids.Add($user.SID.Value)

            $members = @(Get-LocalGroupMember -Group $localUsersGroup.Name -ErrorAction Stop)
            if (@($members | Where-Object { $_.SID.Value -eq $user.SID.Value }).Count -eq 0) {
                Add-LocalGroupMember -Group $localUsersGroup.Name -Member $userName -ErrorAction Stop
            }

            $credentials[$labels[$index]] = [PSCredential]::new("$env:COMPUTERNAME\$userName", $securePassword)
        }
        finally {
            $passwordText = $null
            if (-not $credentials.ContainsKey($labels[$index]) -and $securePassword) { $securePassword.Dispose() }
        }
    }

    $queryName = "ndci-$runId.invalid"
    $serverInfo = @()
    foreach ($index in 0..1) {
        $label = $labels[$index]
        $serverInfo += [pscustomobject]@{
            Label = $label
            Address = $serverAddresses[$index]
            Sentinel = $sentinelAddresses[$index]
            Ready = Join-Path $tempRoot "server-$label.ready"
            Stop = Join-Path $tempRoot "server-$label.stop"
            Log = Join-Path $tempRoot "server-$label.log"
            Stdout = Join-Path $tempRoot "server-$label.stdout"
            Stderr = Join-Path $tempRoot "server-$label.stderr"
        }
    }

    $phase = 'start_dns_servers'
    foreach ($server in $serverInfo) {
        $diagnostic = [pscustomobject]@{ Role = "dns_server_$($server.Label)"; Process = $null; Stdout = $server.Stdout; Stderr = $server.Stderr; Log = $server.Log }
        $diagnosticProcesses.Add($diagnostic)
        $process = Start-ProbeProcess -FilePath $resolvedProbe -Arguments @(
            '--server', $server.Address, $server.Sentinel, $server.Ready, $server.Stop, $server.Log
        ) -StdoutPath $server.Stdout -StderrPath $server.Stderr
        $diagnostic.Process = $process
        $serverProcesses.Add($process)
    }

    $phase = 'wait_dns_server_ready'
    foreach ($server in $serverInfo) {
        $deadline = [DateTime]::UtcNow.AddSeconds(15)
        while (-not (Test-Path -LiteralPath $server.Ready) -and [DateTime]::UtcNow -lt $deadline) {
            $serverProcess = $serverProcesses[$server.Label -eq 'B' ? 1 : 0]
            $serverProcess.Refresh()
            if ($serverProcess.HasExited) { throw 'Un DNS falso finalizó antes de quedar listo.' }
            Start-Sleep -Milliseconds 200
        }
        if (-not (Test-Path -LiteralPath $server.Ready)) {
            throw 'No se pudo iniciar un DNS falso ligado a loopback en el runner.'
        }
    }

    $queryProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
    $stdoutPaths = @{}
    $stderrPaths = @{}
    $expectedSids = @{}
    $phase = 'start_query_processes'
    foreach ($index in 0..1) {
        $label = $labels[$index]
        $server = $serverInfo[$index]
        $stdoutPaths[$label] = Join-Path $tempRoot "query-$label.stdout"
        $stderrPaths[$label] = Join-Path $tempRoot "query-$label.stderr"
        $expectedSids[$label] = $createdSids[$index]
        $diagnostic = [pscustomobject]@{ Role = "client_$label"; Process = $null; Stdout = $stdoutPaths[$label]; Stderr = $stderrPaths[$label]; Log = $null }
        $diagnosticProcesses.Add($diagnostic)
        $process = Start-ProbeProcess -FilePath $resolvedProbe -Arguments @(
            '--query', $server.Address, $queryName, $server.Sentinel, '2'
        ) -StdoutPath $stdoutPaths[$label] -StderrPath $stderrPaths[$label] -Credential $credentials[$label]
        $diagnostic.Process = $process
        $queryProcesses.Add($process)
        $startedProcesses.Add($process)
    }

    $phase = 'wait_query_processes'
    Wait-ForProcesses -Processes $queryProcesses -TimeoutSeconds 45
    foreach ($process in $queryProcesses) {
        try { $process.WaitForExit() } catch { }
    }

    $phase = 'query_exit_codes'
    if ($queryProcesses.Count -ne 2 -or @($queryProcesses | Where-Object { $_.ExitCode -ne 0 }).Count -gt 0) {
        throw 'Una cuenta no pudo completar sus consultas mediante DnsQueryEx.'
    }

    $phase = 'verify_query_output'
    foreach ($index in 0..1) {
        $label = $labels[$index]
        $server = $serverInfo[$index]
        $lines = [IO.File]::ReadAllLines($stdoutPaths[$label])
        $expectedIdentityLine = "NDM_USER_SID=$($expectedSids[$label])"
        $expectedProofLine = "NDM_DNSCLIENT_PROOF=server=$($server.Address);name=$queryName;answers=$($server.Sentinel),$($server.Sentinel)"
        if ($lines.Count -ne 2 -or $lines[0] -cne $expectedIdentityLine -or $lines[1] -cne $expectedProofLine) {
            throw 'El SID o el centinela de la respuesta no coincidió con la cuenta y el DNS de prueba asignados.'
        }
        if (-not [string]::IsNullOrWhiteSpace([IO.File]::ReadAllText($stderrPaths[$label]))) {
            throw 'Un proceso de consulta DNS de prueba produjo un error.'
        }

        $phase = 'verify_received_count'
        $serverLog = @([IO.File]::ReadAllLines($server.Log) | Where-Object { $_ -ceq "qname=$queryName;type=A" -or $_.StartsWith("qname=$queryName;type=A;source=", [StringComparison]::Ordinal) })
        if ($serverLog.Count -lt 2) {
            throw 'El DNS falso no recibió las dos consultas de la cuenta asignada.'
        }
    }

    if ($createdSids.Count -ne 2 -or $createdSids[0] -eq $createdSids[1]) {
        throw 'Las cuentas temporales no tuvieron identidades Windows distintas.'
    }
}
catch {
    $failed = $true
    Write-SafeFailureDiagnostics -FailedPhase $phase -Exception $_.Exception
    Write-Host 'FAIL: no se pudo completar el probe aislado de DNS Client; se omitieron detalles del runner.'
}
finally {
    $phase = 'cleanup'
    foreach ($server in $serverInfo) {
        try { Set-Content -LiteralPath $server.Stop -Value 'stop' -Encoding Ascii -ErrorAction SilentlyContinue }
        catch { }
    }

    foreach ($process in $serverProcesses) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) {
                if (-not $process.WaitForExit(3000)) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
            }
        }
        catch { $cleanupErrors.Add('No se pudo cerrar un DNS falso temporal.') }
        try { $process.Dispose() } catch { }
    }

    foreach ($process in $startedProcesses) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
        }
        catch { $cleanupErrors.Add('No se pudo cerrar un proceso temporal de consulta.') }
        try { $process.Dispose() } catch { }
    }

    foreach ($credential in $credentials.Values) {
        try { $credential.Password.Dispose() } catch { }
    }
    $credentials.Clear()

    foreach ($sid in $createdSids) {
        try {
            $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'" -ErrorAction Stop
            if ($profile -and $profile.Loaded) { throw 'El perfil de prueba sigue cargado.' }
            if ($profile) { Remove-CimInstance -InputObject $profile -ErrorAction Stop }
        }
        catch { $cleanupErrors.Add('No se pudo eliminar un perfil temporal de Windows.') }
    }

    foreach ($userName in $createdUsers) {
        try { Remove-LocalUser -Name $userName -ErrorAction Stop }
        catch { $cleanupErrors.Add('No se pudo eliminar una cuenta local temporal.') }
    }

    if ($tempRootCreated -and (Test-Path -LiteralPath $tempRoot)) {
        try {
            $resolvedTempRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $tempRoot).Path)
            if (-not $resolvedTempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'La carpeta temporal resuelta salió de RUNNER_TEMP.'
            }
            Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force -ErrorAction Stop
        }
        catch { $cleanupErrors.Add('No se pudo eliminar la carpeta temporal aislada.') }
    }

    if ($dnsSnapshotCaptured) {
        $phase = 'dns_snapshot_after'
        try {
            $dnsSnapshotAfter = Get-DnsAdapterSnapshot
            if ($dnsSnapshotAfter -cne $dnsSnapshotBefore) {
                $failed = $true
                Write-Host 'FAIL: cambiaron los servidores DNS de adaptadores durante el probe.'
            }
            else {
                Write-Host 'PASS: los servidores DNS configurados en los adaptadores permanecieron intactos.'
            }
        }
        catch {
            $failed = $true
            $cleanupErrors.Add('No se pudo verificar la configuración DNS de adaptadores al finalizar.')
        }
    }

    $summary = @(
        '## Probe de DNS Client con dos cuentas locales'
        ''
        '- Dos SID temporales consultan el mismo nombre `.invalid` mediante `DnsQueryEx` y listas de servidores explícitas ligadas a 127.0.0.2 y 127.0.0.3.'
        '- Cada DNS UDP local solo devuelve un centinela reservado diferente; las consultas evitan caché y HOSTS.'
        '- No cambia adaptadores, NRPT, HOSTS, firewall ni el resolver predeterminado; verifica la configuración DNS de adaptadores antes y después.'
        '- Alcance: valida el uso de la API DNS de Windows con DNS explícito de loopback. No prueba aislamiento de NextDNS Manager, DNS predeterminado, sesiones WTS, WFP, IPv6, TCP ni DoH propio de aplicaciones.'
    ) -join [Environment]::NewLine
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
        try { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $summary -Encoding utf8 }
        catch { $cleanupErrors.Add('No se pudo escribir el resumen de alcance.') }
    }
}

if ($cleanupErrors.Count -gt 0) {
    $failed = $true
    Write-Host "DIAG phase=cleanup category=cleanup_failed count=$($cleanupErrors.Count)"
    Write-Host 'FAIL: la limpieza del runner descartable no quedó completa.'
}

if ($failed) { exit 1 }

Write-Host 'PASS: dos SID distintos obtuvieron centinelas DNS distintos mediante DnsQueryEx y DNS falso en loopback.'
