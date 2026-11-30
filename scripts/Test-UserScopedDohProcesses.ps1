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
$cleanupErrors = [System.Collections.Generic.List[string]]::new()
$tempRoot = $null
$tempRootCreated = $false
$dnsSnapshotBefore = $null
$dnsSnapshotCaptured = $false
$failed = $false
$runnerTempPath = $null
$runnerTempPrefix = $null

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
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create()
    try {
        $rng.GetBytes($bytes)
        return ('Aa9!' + [Convert]::ToBase64String($bytes))
    }
    finally {
        [Array]::Clear($bytes, 0, $bytes.Length)
        $rng.Dispose()
    }
}

function ConvertTo-ProcessArgument {
    param([Parameter(Mandatory = $true)][string] $Value)
    '"' + $Value.Replace('"', '\"') + '"'
}

function Wait-ForProbeProcesses {
    param(
        [Parameter(Mandatory = $true)]
        [System.Collections.Generic.List[System.Diagnostics.Process]] $Processes,
        [int] $TimeoutSeconds = 60
    )

    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        $running = @()
        foreach ($process in $Processes) {
            try {
                $process.Refresh()
                if (-not $process.HasExited) { $running += $process }
            }
            catch {
                throw 'No se pudo comprobar el estado de un proceso de prueba.'
            }
        }
        if ($running.Count -eq 0) { return }
        Start-Sleep -Milliseconds 200
    }

    foreach ($process in $Processes) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            }
        }
        catch { }
    }
    throw 'La prueba de consola excedió el tiempo permitido.'
}

function Wait-ForProfileUnload {
    param([Parameter(Mandatory = $true)][string] $Sid)

    $profile = $null
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$Sid'" -ErrorAction Stop
        if (-not $profile -or -not $profile.Loaded) { return $profile }
        Start-Sleep -Seconds 1
    }
    throw 'Un perfil temporal permaneció cargado después de cerrar el proceso.'
}

try {
    if ($env:GITHUB_ACTIONS -ne 'true' -or
        $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
        [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
        throw 'El test solo se ejecuta en un runner Windows hospedado por GitHub.'
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'El runner no tiene permisos para crear cuentas locales temporales.'
    }

    $resolvedProbe = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $ProbePath -ErrorAction Stop).Path)
    $runnerTempPath = [IO.Path]::GetFullPath($env:RUNNER_TEMP)
    $runnerTempPrefix = $runnerTempPath.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
    if (-not $resolvedProbe.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolvedProbe) -ine 'UserScopedDohProbe.exe') {
        throw 'El ejecutable de prueba no está en la carpeta temporal esperada.'
    }

    $dnsSnapshotBefore = Get-DnsAdapterSnapshot
    $dnsSnapshotCaptured = $true

    $runId = [Guid]::NewGuid().ToString('N')
    $tempRoot = [IO.Path]::GetFullPath((Join-Path $runnerTempPath "nextdns-user-probe-$runId"))
    if (-not $tempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        (Test-Path -LiteralPath $tempRoot)) {
        throw 'No se pudo reservar una carpeta temporal exclusiva.'
    }
    New-Item -ItemType Directory -Path $tempRoot -ErrorAction Stop | Out-Null
    $tempRootCreated = $true

    $suffix = $runId.Substring(0, 10)
    $userNames = @("ndmp1_$suffix", "ndmp2_$suffix")
    $labels = @('A', 'B')
    $localUsersGroup = Get-LocalGroup | Where-Object { $_.SID.Value -eq 'S-1-5-32-545' } | Select-Object -First 1
    if (-not $localUsersGroup) { throw 'No se encontró el grupo local estándar de usuarios.' }

    foreach ($index in 0..1) {
        $userName = $userNames[$index]
        $passwordText = New-TemporaryPassword
        $securePassword = ConvertTo-SecureString -String $passwordText -AsPlainText -Force
        try {
            $user = New-LocalUser -Name $userName -Password $securePassword -AccountNeverExpires -PasswordNeverExpires -UserMayNotChangePassword -Description 'Ephemeral offline DNS process context probe'
            $createdUsers.Add($userName)
            $createdSids.Add($user.SID.Value)

            $members = @(Get-LocalGroupMember -Group $localUsersGroup.Name -ErrorAction Stop)
            $isStandardUser = @($members | Where-Object { $_.SID.Value -eq $user.SID.Value }).Count -gt 0
            if (-not $isStandardUser) {
                Add-LocalGroupMember -Group $localUsersGroup.Name -Member $userName -ErrorAction Stop
            }

            $credentials[$labels[$index]] = [PSCredential]::new("$env:COMPUTERNAME\$userName", $securePassword)
        }
        finally {
            $passwordText = $null
            if (-not $credentials.ContainsKey($labels[$index]) -and $securePassword) {
                $securePassword.Dispose()
            }
        }
    }

    $workerPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'Invoke-UserScopedDohProbeWorker.ps1'))
    if (-not (Test-Path -LiteralPath $workerPath -PathType Leaf)) {
        throw 'No se encontró el worker de prueba.'
    }
    $powerShellPath = [IO.Path]::GetFullPath((Join-Path $PSHOME 'pwsh.exe'))
    if (-not (Test-Path -LiteralPath $powerShellPath -PathType Leaf)) {
        throw 'No se encontró PowerShell para iniciar los procesos temporales.'
    }

    $stdoutPaths = @{}
    $stderrPaths = @{}
    $expectedSids = @{}
    foreach ($index in 0..1) {
        $label = $labels[$index]
        $stdoutPaths[$label] = Join-Path $tempRoot "stdout-$label.txt"
        $stderrPaths[$label] = Join-Path $tempRoot "stderr-$label.txt"
        $expectedSids[$label] = $createdSids[$index]

        $arguments = @(
            '-NoLogo'
            '-NoProfile'
            '-NonInteractive'
            '-ExecutionPolicy'
            'Bypass'
            '-File'
            (ConvertTo-ProcessArgument $workerPath)
            '-ProbePath'
            (ConvertTo-ProcessArgument $resolvedProbe)
        )
        $argumentLine = $arguments -join ' '

        $process = Start-Process -FilePath $powerShellPath -ArgumentList $argumentLine -Credential $credentials[$label] -WindowStyle Hidden -RedirectStandardOutput $stdoutPaths[$label] -RedirectStandardError $stderrPaths[$label] -PassThru -ErrorAction Stop
        $startedProcesses.Add($process)
    }

    Wait-ForProbeProcesses -Processes $startedProcesses -TimeoutSeconds 60
    foreach ($process in $startedProcesses) {
        try { $process.WaitForExit() } catch { }
    }

    if ($startedProcesses.Count -ne 2 -or @($startedProcesses | Where-Object { $_.ExitCode -ne 0 }).Count -ne 0) {
        throw 'Al menos una cuenta no completó la consulta DoH de prueba.'
    }

    foreach ($label in $labels) {
        $lines = [IO.File]::ReadAllLines($stdoutPaths[$label])
        $expectedIdentityLine = "NDM_USER_SID=$($expectedSids[$label])"
        if ($lines.Count -ne 2 -or $lines[0] -cne $expectedIdentityLine -or $lines[1] -cne 'DOH-QUERY-OK') {
            throw 'La identidad del proceso o el resultado DoH no coincidió.'
        }

        $stderr = [IO.File]::ReadAllText($stderrPaths[$label])
        if (-not [string]::IsNullOrWhiteSpace($stderr)) {
            throw 'Un proceso temporal produjo un error.'
        }
    }

    if ($createdSids.Count -ne 2 -or $createdSids[0] -eq $createdSids[1]) {
        throw 'Las cuentas temporales no tuvieron identidades Windows distintas.'
    }
}
catch {
    $failed = $true
    Write-Host 'FAIL: la prueba de procesos DNS por usuario no pudo completarse; se omitieron detalles potencialmente sensibles.'
}
finally {
    foreach ($process in $startedProcesses) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) {
                Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue
            }
        }
        catch { $cleanupErrors.Add('No se pudo cerrar un proceso temporal.') }
        try { $process.Dispose() } catch { }
    }

    foreach ($credential in $credentials.Values) {
        try { $credential.Password.Dispose() } catch { }
    }
    $credentials.Clear()

    foreach ($sid in $createdSids) {
        try {
            $profile = Wait-ForProfileUnload -Sid $sid
            if ($profile) { Remove-CimInstance -InputObject $profile -ErrorAction Stop }
        }
        catch { $cleanupErrors.Add('No se pudo eliminar un perfil de Windows temporal.') }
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
        try {
            $dnsSnapshotAfter = Get-DnsAdapterSnapshot
            if ($dnsSnapshotAfter -cne $dnsSnapshotBefore) {
                $failed = $true
                Write-Host 'FAIL: cambiaron los servidores DNS de los adaptadores durante la prueba.'
            }
            else {
                Write-Host 'PASS: los servidores DNS de los adaptadores permanecieron intactos.'
            }
        }
        catch {
            $failed = $true
            $cleanupErrors.Add('No se pudo verificar el estado DNS de los adaptadores al finalizar.')
        }
    }

    $summary = @(
        '## Prueba de procesos DNS bajo dos cuentas locales'
        ''
        '- Ejecuta una consulta DoH HTTPS de example.com bajo dos SID locales distintos con Start-Process -Credential.'
        '- Usa el ID sintético abcdef por stdin; el probe descarta la respuesta y no guarda perfiles.'
        '- Compara los servidores DNS de los adaptadores antes y después.'
        '- No prueba sesiones WTS simultáneas ni el aislamiento DNS de aplicaciones ordinarias.'
    ) -join [Environment]::NewLine
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
        try { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $summary -Encoding utf8 }
        catch { $cleanupErrors.Add('No se pudo escribir el resumen de alcance.') }
    }
}

if ($cleanupErrors.Count -gt 0) {
    $failed = $true
    Write-Host 'FAIL: la limpieza no quedó completa; se omitieron detalles del runner.'
}

if ($failed) { exit 1 }

Write-Host 'PASS: dos cuentas locales distintas completaron la consulta DoH HTTPS de prueba con Start-Process -Credential.'
Write-Host 'LIMIT: no se probaron sesiones WTS simultáneas ni aislamiento DNS de aplicaciones ordinarias.'
