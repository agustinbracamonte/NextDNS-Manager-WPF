param(
    [Parameter(Mandatory = $true)]
    [string] $DnsStubPath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$failed = $false
$phase = 'runner_guard'
$createdUsers = [System.Collections.Generic.List[string]]::new()
$createdSids = [System.Collections.Generic.List[string]]::new()
$credentials = @{}
$startedProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$dnsServerProcess = $null
$systemTaskName = $null
$tempRoot = $null
$tempRootCreated = $false
$profileInstalled = $false
$dnsSnapshotBefore = $null
$dnsSnapshotCaptured = $false
$runnerTempPrefix = $null
$resolvedDnsStub = $null
$stopPath = $null
$cleanupErrors = [System.Collections.Generic.List[string]]::new()
$runId = $null
$profileName = $null
$suffix = $null
$namespace = $null
$queryName = $null
$xmlPath = $null
$bridgeScriptPath = $null
$checkScriptPath = $null
$dnsReadyPath = $null
$dnsStdoutPath = $null
$dnsStderrPath = $null
$serverLog = $null
$expectedAddress = '203.0.113.53'

function Get-SafeExceptionCategory {
    param([Parameter(Mandatory = $true)][Exception] $Exception)
    switch ($Exception.GetType().Name) {
        'UnauthorizedAccessException' { 'access_denied' }
        'CimException' { 'wmi_bridge' }
        'ManagementException' { 'wmi_bridge' }
        'CommandNotFoundException' { 'cmdlet_unavailable' }
        'FileNotFoundException' { 'input_missing' }
        'IOException' { 'io' }
        'SocketException' { 'socket' }
        'TimeoutException' { 'timeout' }
        'InvalidOperationException' { 'invalid_operation' }
        default { 'unexpected' }
    }
}

function Get-SafeExceptionDetails {
    param([Parameter(Mandatory = $true)][Exception] $Exception)

    $allowedTypes = @(
        'ArgumentException', 'CimException', 'COMException', 'FileNotFoundException',
        'IOException', 'InvalidOperationException', 'ManagementException', 'MethodException',
        'MethodInvocationException', 'ObjectNotFoundException', 'PSInvalidOperationException',
        'ParameterBindingException', 'TypeLoadException', 'UnauthorizedAccessException',
        'Win32Exception'
    )
    $chain = [System.Collections.Generic.List[Exception]]::new()
    $current = $Exception
    for ($depth = 0; $null -ne $current -and $depth -lt 8; $depth++) {
        $chain.Add($current)
        $current = $current.InnerException
    }

    $outerName = $chain[0].GetType().Name
    $root = $chain[$chain.Count - 1]
    $rootName = $root.GetType().Name
    if ($allowedTypes -cnotcontains $outerName) { $outerName = 'Other' }
    if ($allowedTypes -cnotcontains $rootName) { $rootName = 'Other' }
    $unsignedHResult = [uint32]([int64]$root.HResult -band 4294967295L)
    [pscustomobject]@{
        ExceptionType = $outerName
        RootType = $rootName
        HResult = ('0x{0:X8}' -f $unsignedHResult)
    }
}

function Test-SafeExceptionDetails {
    param(
        [Parameter(Mandatory = $true)][string] $ExceptionType,
        [Parameter(Mandatory = $true)][string] $RootType,
        [Parameter(Mandatory = $true)][string] $HResult
    )
    $allowedTypes = @(
        'ArgumentException', 'CimException', 'COMException', 'FileNotFoundException',
        'IOException', 'InvalidOperationException', 'ManagementException', 'MethodException',
        'MethodInvocationException', 'ObjectNotFoundException', 'Other', 'PSInvalidOperationException',
        'ParameterBindingException', 'TypeLoadException', 'UnauthorizedAccessException',
        'Win32Exception'
    )
    ($allowedTypes -ccontains $ExceptionType) -and
        ($allowedTypes -ccontains $RootType) -and
        ($HResult -cmatch '^0x[0-9A-F]{8}$')
}

function New-SystemBridgeDiagnosticMarker {
    param(
        [Parameter(Mandatory = $true)][string] $Subphase,
        [Parameter(Mandatory = $true)][string] $Category
    )
    "BRIDGE_DIAG phase=$Subphase category=$Category exception=Other root=Other hresult=0x00000000"
}

function Test-AllowedSystemBridgeDiagnostic {
    param(
        [Parameter(Mandatory = $true)][string] $Subphase,
        [Parameter(Mandatory = $true)][string] $Category
    )
    $allowedSubphases = @(
        'create_task_action', 'register_task', 'start_task', 'wait_worker', 'worker', 'task_exit',
        'system_identity', 'validate_sid', 'validate_profile_name', 'wmi_class_lookup',
        'create_cim_options', 'set_user_context', 'create_cim_session', 'read_profile_xml',
        'create_profile', 'enumerate_profiles', 'delete_profile'
    )
    $allowedCategories = @(
        'access_denied', 'wmi_bridge', 'input_missing', 'invalid_argument', 'cim_api_unavailable',
        'worker_failed', 'timeout', 'invalid_operation', 'unexpected', 'cmdlet_unavailable',
        'io', 'task_failed', 'worker_result_missing', 'invalid_worker_result', 'task_exit_failed'
    )
    ($allowedSubphases -ccontains $Subphase) -and ($allowedCategories -ccontains $Category)
}

function Write-SystemBridgeDiagnostic {
    param([Parameter(Mandatory = $true)][Exception] $Exception)

    $subphase = 'worker'
    $category = 'worker_failed'
    $exceptionType = 'Other'
    $rootType = 'Other'
    $hresult = '0x00000000'
    if ($Exception.Message -cmatch '^BRIDGE_DIAG phase=([a-z_]+) category=([a-z_]+) exception=([A-Za-z][A-Za-z0-9]*) root=([A-Za-z][A-Za-z0-9]*) hresult=(0x[0-9A-F]{8})$') {
        $candidatePhase = $Matches[1]
        $candidateCategory = $Matches[2]
        $candidateExceptionType = $Matches[3]
        $candidateRootType = $Matches[4]
        $candidateHResult = $Matches[5]
        if ((Test-AllowedSystemBridgeDiagnostic -Subphase $candidatePhase -Category $candidateCategory) -and
            (Test-SafeExceptionDetails -ExceptionType $candidateExceptionType -RootType $candidateRootType -HResult $candidateHResult)) {
            $subphase = $candidatePhase
            $category = $candidateCategory
            $exceptionType = $candidateExceptionType
            $rootType = $candidateRootType
            $hresult = $candidateHResult
        }
    }
    Write-Host "DIAG phase=system_bridge_$subphase category=$category exception=$exceptionType root=$rootType hresult=$hresult"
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

function Start-ProcessWithArguments {
    param(
        [Parameter(Mandatory = $true)][string] $FilePath,
        [Parameter(Mandatory = $true)][string[]] $Arguments,
        [Parameter(Mandatory = $true)][string] $StdoutPath,
        [Parameter(Mandatory = $true)][string] $StderrPath,
        [PSCredential] $Credential,
        [switch] $LoadUserProfile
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
    if ($LoadUserProfile) { $options.LoadUserProfile = $true }
    Start-Process @options
}

function Invoke-SystemBridgeWorker {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Install', 'Remove')][string] $Operation,
        [Parameter(Mandatory = $true)][string] $UserSid
    )

    $workerResult = Join-Path $tempRoot "bridge-$($Operation.ToLowerInvariant()).result"
    $workerStdout = Join-Path $tempRoot "bridge-$($Operation.ToLowerInvariant()).stdout"
    $workerStderr = Join-Path $tempRoot "bridge-$($Operation.ToLowerInvariant()).stderr"
    Remove-Item -LiteralPath $workerResult, $workerStdout, $workerStderr -Force -ErrorAction SilentlyContinue

    $taskName = "NextDnsVpnv2Nrpt-$runId"
    $taskRegistered = $false
    $subphase = 'create_task_action'
    try {
        $powershellExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = @(
            '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
            '-File', $bridgeScriptPath,
            '-Operation', $Operation,
            '-UserSid', $UserSid,
            '-ProfileName', $profileName,
            '-XmlPath', $xmlPath,
            '-ResultPath', $workerResult
        )
        $action = New-ScheduledTaskAction -Execute $powershellExe -Argument (($arguments | ForEach-Object { ConvertTo-ProcessArgument ([string]$_) }) -join ' ')
        $trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(2)
        $principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

        $subphase = 'register_task'
        $null = Register-ScheduledTask -TaskName $taskName -Action $action -Trigger $trigger -Principal $principal -Force -ErrorAction Stop
        $taskRegistered = $true
        $script:systemTaskName = $taskName

        $subphase = 'start_task'
        Start-ScheduledTask -TaskName $taskName -ErrorAction Stop

        $subphase = 'wait_worker'
        $deadline = [DateTime]::UtcNow.AddSeconds(30)
        while ([DateTime]::UtcNow -lt $deadline -and -not (Test-Path -LiteralPath $workerResult -PathType Leaf)) {
            Start-Sleep -Milliseconds 200
        }
        if (-not (Test-Path -LiteralPath $workerResult -PathType Leaf)) {
            throw [InvalidOperationException]::new((New-SystemBridgeDiagnosticMarker -Subphase 'wait_worker' -Category 'worker_result_missing'))
        }

        $subphase = 'worker'
        $resultText = [IO.File]::ReadAllText($workerResult).Trim()
        if ($resultText -cne "PASS action=$($Operation.ToLowerInvariant())") {
            if ($resultText -cmatch '^FAIL action=(install|remove) phase=([a-z_]+) category=([a-z_]+) exception=([A-Za-z][A-Za-z0-9]*) root=([A-Za-z][A-Za-z0-9]*) hresult=(0x[0-9A-F]{8})$') {
                $failureAction = $Matches[1]
                $failurePhase = $Matches[2]
                $failureCategory = $Matches[3]
                $failureExceptionType = $Matches[4]
                $failureRootType = $Matches[5]
                $failureHResult = $Matches[6]
                if ($failureAction -ceq $Operation.ToLowerInvariant() -and
                    (Test-AllowedSystemBridgeDiagnostic -Subphase $failurePhase -Category $failureCategory) -and
                    (Test-SafeExceptionDetails -ExceptionType $failureExceptionType -RootType $failureRootType -HResult $failureHResult)) {
                    $marker = "BRIDGE_DIAG phase=$failurePhase category=$failureCategory exception=$failureExceptionType root=$failureRootType hresult=$failureHResult"
                    throw [InvalidOperationException]::new($marker)
                }
            }
            throw [InvalidOperationException]::new((New-SystemBridgeDiagnosticMarker -Subphase 'worker' -Category 'invalid_worker_result'))
        }

        if ($Operation -eq 'Install') { $script:profileInstalled = $true }
        else { $script:profileInstalled = $false }

        $subphase = 'task_exit'
        $taskDeadline = [DateTime]::UtcNow.AddSeconds(10)
        do {
            $taskState = (Get-ScheduledTask -TaskName $taskName -ErrorAction Stop).State
            if ($taskState -eq 'Ready') { break }
            Start-Sleep -Milliseconds 200
        } while ([DateTime]::UtcNow -lt $taskDeadline)
        if ($taskState -ne 'Ready') {
            throw [InvalidOperationException]::new((New-SystemBridgeDiagnosticMarker -Subphase 'task_exit' -Category 'timeout'))
        }
        $taskInfo = Get-ScheduledTaskInfo -TaskName $taskName -ErrorAction Stop
        if ($taskInfo.LastTaskResult -ne 0) {
            throw [InvalidOperationException]::new((New-SystemBridgeDiagnosticMarker -Subphase 'task_exit' -Category 'task_exit_failed'))
        }
    }
    catch {
        if ($_.Exception.Message -cmatch '^BRIDGE_DIAG phase=([a-z_]+) category=([a-z_]+) exception=([A-Za-z][A-Za-z0-9]*) root=([A-Za-z][A-Za-z0-9]*) hresult=(0x[0-9A-F]{8})$') {
            $markerPhase = $Matches[1]
            $markerCategory = $Matches[2]
            $markerExceptionType = $Matches[3]
            $markerRootType = $Matches[4]
            $markerHResult = $Matches[5]
            if ((Test-AllowedSystemBridgeDiagnostic -Subphase $markerPhase -Category $markerCategory) -and
                (Test-SafeExceptionDetails -ExceptionType $markerExceptionType -RootType $markerRootType -HResult $markerHResult)) {
                $safeMarker = "BRIDGE_DIAG phase=$markerPhase category=$markerCategory exception=$markerExceptionType root=$markerRootType hresult=$markerHResult"
                throw [InvalidOperationException]::new($safeMarker)
            }
        }
        $category = Get-SafeExceptionCategory -Exception $_.Exception
        if (-not (Test-AllowedSystemBridgeDiagnostic -Subphase $subphase -Category $category)) {
            $category = 'unexpected'
        }
        $details = Get-SafeExceptionDetails -Exception $_.Exception
        throw [InvalidOperationException]::new("BRIDGE_DIAG phase=$subphase category=$category exception=$($details.ExceptionType) root=$($details.RootType) hresult=$($details.HResult)")
    }
    finally {
        if ($taskRegistered) {
            try { Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null }
            catch { $cleanupErrors.Add('No se pudo eliminar una tarea SYSTEM temporal.') }
        }
        $script:systemTaskName = $null
    }
}

function Invoke-UserCheck {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('Target', 'Control', 'Cleanup')][string] $Mode,
        [Parameter(Mandatory = $true)][string] $UserSid,
        [Parameter(Mandatory = $true)][PSCredential] $Credential
    )

    $resultPath = Join-Path $tempRoot "user-$($Mode.ToLowerInvariant()).result"
    $stdoutPath = Join-Path $tempRoot "user-$($Mode.ToLowerInvariant()).stdout"
    $stderrPath = Join-Path $tempRoot "user-$($Mode.ToLowerInvariant()).stderr"
    Remove-Item -LiteralPath $resultPath, $stdoutPath, $stderrPath -Force -ErrorAction SilentlyContinue

    $powershellExe = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $arguments = @(
        '-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass',
        '-File', $checkScriptPath,
        '-Mode', $Mode,
        '-ExpectedSid', $UserSid,
        '-ProfileName', $profileName,
        '-Namespace', $namespace,
        '-QueryName', $queryName,
        '-ExpectedAddress', $expectedAddress,
        '-ResultPath', $resultPath
    )
    $process = Start-ProcessWithArguments -FilePath $powershellExe -Arguments $arguments `
        -StdoutPath $stdoutPath -StderrPath $stderrPath -Credential $Credential -LoadUserProfile
    $startedProcesses.Add($process)
    if (-not $process.WaitForExit(45000)) {
        try { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue } catch { }
        throw [TimeoutException]::new("The $Mode user-context check timed out.")
    }
    $process.Refresh()
    if ($process.ExitCode -ne 0 -or -not (Test-Path -LiteralPath $resultPath -PathType Leaf)) {
        $category = 'user_context_check'
        if (Test-Path -LiteralPath $resultPath -PathType Leaf) {
            $marker = [IO.File]::ReadAllText($resultPath).Trim()
            if ($marker -match '^FAIL mode=[a-z]+ category=([a-z_]+)$') { $category = $Matches[1] }
        }
        throw [InvalidOperationException]::new("User-context check failed: mode=$($Mode.ToLowerInvariant()) category=$category")
    }

    $marker = [IO.File]::ReadAllText($resultPath).Trim()
    if ($marker -notmatch '^PASS mode=[a-z]+(?: [a-z_]+=(?:true|false|loopback))+?$') {
        throw [InvalidOperationException]::new("User-context check returned an unexpected safe marker for $Mode.")
    }
    Write-Host $marker
}

try {
    if ($env:GITHUB_ACTIONS -ne 'true' -or
        $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
        [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
        throw 'Este experimento solo se ejecuta en un runner Windows hospedado y descartable de GitHub.'
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'El runner hospedado debe permitir cuentas locales y tareas temporales SYSTEM.'
    }

    $phase = 'probe_path'
    $resolvedDnsStub = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $DnsStubPath -ErrorAction Stop).Path)
    $runnerTempPath = [IO.Path]::GetFullPath($env:RUNNER_TEMP)
    $runnerTempPrefix = $runnerTempPath.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
    if (-not $resolvedDnsStub.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolvedDnsStub) -ine 'DnsClientIsolationProbe.exe') {
        throw 'El DNS falso no está en la carpeta temporal esperada.'
    }

    $phase = 'script_paths'
    $bridgeScriptPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'Invoke-Vpnv2UserNrptBridge.ps1'))
    $checkScriptPath = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot 'Invoke-Vpnv2UserNrptCheck.ps1'))
    if (-not (Test-Path -LiteralPath $bridgeScriptPath -PathType Leaf) -or -not (Test-Path -LiteralPath $checkScriptPath -PathType Leaf)) {
        throw 'No se encontraron los workers del experimento VPNv2.'
    }

    $phase = 'dns_snapshot_before'
    $dnsSnapshotBefore = Get-DnsAdapterSnapshot
    $dnsSnapshotCaptured = $true

    $phase = 'temp_workspace'
    $runId = [Guid]::NewGuid().ToString('N')
    $tempRoot = [IO.Path]::GetFullPath((Join-Path $env:RUNNER_TEMP "nextdns-vpnv2-nrpt-$runId"))
    if (-not $tempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $tempRoot)) {
        throw 'No se pudo reservar una carpeta temporal exclusiva dentro de RUNNER_TEMP.'
    }
    New-Item -ItemType Directory -Path $tempRoot -ErrorAction Stop | Out-Null
    $tempRootCreated = $true

    $profileName = "CI-NRPT-$runId"
    $suffix = "ci-$runId.invalid"
    $namespace = ".$suffix"
    $queryName = "probe-$runId.$suffix."
    $xmlPath = Join-Path $tempRoot 'vpn-profile.xml'
    $profileXml = @"
<VPNProfile>
  <ProfileName>$profileName</ProfileName>
  <AlwaysOn>false</AlwaysOn>
  <DomainNameInformation>
    <DomainName>$namespace</DomainName>
    <DnsServers>127.0.0.1</DnsServers>
    <Persistent>true</Persistent>
  </DomainNameInformation>
  <NativeProfile>
    <Servers>192.0.2.1</Servers>
    <RoutingPolicyType>SplitTunnel</RoutingPolicyType>
    <NativeProtocolType>IKEv2</NativeProtocolType>
    <Authentication>
      <MachineMethod>Certificate</MachineMethod>
    </Authentication>
  </NativeProfile>
</VPNProfile>
"@
    [IO.File]::WriteAllText($xmlPath, $profileXml, [Text.UTF8Encoding]::new($false))

    $phase = 'create_test_accounts'
    $randomSuffix = $runId.Substring(0, 10)
    $targetName = "vnrptA_$randomSuffix"
    $controlName = "vnrptB_$randomSuffix"
    $usersGroup = Get-LocalGroup | Where-Object { $_.SID.Value -eq 'S-1-5-32-545' } | Select-Object -First 1
    if (-not $usersGroup) { throw 'No se encontró el grupo local Users estándar.' }

    foreach ($userName in @($targetName, $controlName)) {
        $passwordText = New-TemporaryPassword
        $securePassword = ConvertTo-SecureString -String $passwordText -AsPlainText -Force
        try {
            $user = New-LocalUser -Name $userName -Password $securePassword -AccountNeverExpires `
                -PasswordNeverExpires -UserMayNotChangePassword -Description 'Ephemeral VPNv2 per-user NRPT probe'
            $createdUsers.Add($userName)
            $createdSids.Add($user.SID.Value)
            $members = @(Get-LocalGroupMember -Group $usersGroup.Name -ErrorAction Stop)
            if (@($members | Where-Object { $_.SID.Value -eq $user.SID.Value }).Count -eq 0) {
                Add-LocalGroupMember -Group $usersGroup.Name -Member $userName -ErrorAction Stop
            }
            $credentials[$userName] = [PSCredential]::new("$env:COMPUTERNAME\$userName", $securePassword)
        }
        finally {
            $passwordText = $null
            if (-not $credentials.ContainsKey($userName) -and $securePassword) { $securePassword.Dispose() }
        }
    }

    if ($createdSids.Count -ne 2 -or $createdSids[0] -eq $createdSids[1]) {
        throw 'Las cuentas temporales no recibieron SID distintos.'
    }

    $phase = 'start_loopback_dns'
    $dnsReadyPath = Join-Path $tempRoot 'dns.ready'
    $stopPath = Join-Path $tempRoot 'dns.stop'
    $serverLog = Join-Path $tempRoot 'dns.log'
    $dnsStdoutPath = Join-Path $tempRoot 'dns.stdout'
    $dnsStderrPath = Join-Path $tempRoot 'dns.stderr'
    $dnsServerProcess = Start-ProcessWithArguments -FilePath $resolvedDnsStub -Arguments @(
        '--server', '127.0.0.1', $expectedAddress, $dnsReadyPath, $stopPath, $serverLog
    ) -StdoutPath $dnsStdoutPath -StderrPath $dnsStderrPath
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath $dnsReadyPath -PathType Leaf) -and [DateTime]::UtcNow -lt $deadline) {
        $dnsServerProcess.Refresh()
        if ($dnsServerProcess.HasExited) { throw 'El DNS falso de loopback no pudo iniciar.' }
        Start-Sleep -Milliseconds 200
    }
    if (-not (Test-Path -LiteralPath $dnsReadyPath -PathType Leaf)) {
        throw 'El DNS falso de loopback excedió el tiempo de inicio.'
    }

    $phase = 'install_user_profile_system'
    $profileInstallAttempted = $true
    Invoke-SystemBridgeWorker -Operation Install -UserSid $createdSids[0]
    $profileInstalled = $true
    Write-Host 'PASS phase=system_bridge_install context=target_sid'

    $phase = 'verify_target_resolution'
    Invoke-UserCheck -Mode Target -UserSid $createdSids[0] -Credential $credentials[$targetName]
    $phase = 'verify_other_sid_isolation'
    Invoke-UserCheck -Mode Control -UserSid $createdSids[1] -Credential $credentials[$controlName]

    $phase = 'verify_fake_dns_log'
    if (-not (Test-Path -LiteralPath $serverLog -PathType Leaf)) { throw 'El DNS falso no produjo registro de consulta.' }
    $matchingQueries = @([IO.File]::ReadAllLines($serverLog) | Where-Object {
        $_ -match ('^qname=' + [Regex]::Escape($queryName.TrimEnd('.').ToLowerInvariant()) + ';type=A;source=127\.0\.0\.1:')
    })
    if ($matchingQueries.Count -lt 1) { throw 'El DNS falso no recibió la consulta NRPT sintética de loopback.' }

    $phase = 'remove_user_profile_system'
    Invoke-SystemBridgeWorker -Operation Remove -UserSid $createdSids[0]
    $profileInstalled = $false
    $profileInstallAttempted = $false
    Write-Host 'PASS phase=system_bridge_remove context=target_sid'

    $phase = 'verify_profile_cleanup'
    Invoke-UserCheck -Mode Cleanup -UserSid $createdSids[0] -Credential $credentials[$targetName]
}
catch {
    $failed = $true
    if ($phase -match 'system|profile_system') {
        Write-SystemBridgeDiagnostic -Exception $_.Exception
        Write-Host 'FAIL: SYSTEM/WMI Bridge no completó la operación del SID objetivo; se omitieron SID, credenciales y el mensaje original.'
    }
    else {
        $category = Get-SafeExceptionCategory -Exception $_.Exception
        Write-Host "DIAG phase=$phase category=$category"
        Write-Host 'FAIL: el experimento VPNv2 per-user NRPT no se completó; no se imprimieron SID, credenciales ni detalles del runner.'
    }
}
finally {
    if ($profileInstallAttempted -and $createdSids.Count -gt 0 -and $tempRootCreated) {
        try {
            $phase = 'cleanup_remove_profile'
            Invoke-SystemBridgeWorker -Operation Remove -UserSid $createdSids[0]
            $profileInstalled = $false
            $profileInstallAttempted = $false
            Write-Host 'PASS phase=cleanup_remove_profile'
        }
        catch {
            if ($_.Exception.Message -cmatch '^BRIDGE_DIAG phase=([a-z_]+) category=([a-z_]+) exception=([A-Za-z][A-Za-z0-9]*) root=([A-Za-z][A-Za-z0-9]*) hresult=(0x[0-9A-F]{8})$') {
                $subphase = $Matches[1]
                $category = $Matches[2]
                $exceptionType = $Matches[3]
                $rootType = $Matches[4]
                $hresult = $Matches[5]
                if ((Test-AllowedSystemBridgeDiagnostic -Subphase $subphase -Category $category) -and
                    (Test-SafeExceptionDetails -ExceptionType $exceptionType -RootType $rootType -HResult $hresult)) {
                    Write-Host "DIAG phase=cleanup_system_bridge_$subphase category=$category exception=$exceptionType root=$rootType hresult=$hresult"
                }
                else {
                    Write-Host 'DIAG phase=cleanup_system_bridge_worker category=cleanup_failed'
                }
            }
            else {
                Write-Host 'DIAG phase=cleanup_system_bridge_worker category=cleanup_failed'
            }
            $cleanupErrors.Add('No se pudo confirmar la retirada del perfil VPNv2/NRPT temporal por WMI Bridge SYSTEM.')
        }
    }

    if ($stopPath) {
        try { [IO.File]::WriteAllText($stopPath, 'stop', [Text.Encoding]::ASCII) } catch { }
    }
    if ($dnsServerProcess) {
        try {
            $dnsServerProcess.Refresh()
            if (-not $dnsServerProcess.HasExited -and -not $dnsServerProcess.WaitForExit(3000)) {
                Stop-Process -Id $dnsServerProcess.Id -Force -ErrorAction SilentlyContinue
            }
        }
        catch { $cleanupErrors.Add('No se pudo cerrar el DNS falso de loopback.') }
        try { $dnsServerProcess.Dispose() } catch { }
    }

    foreach ($process in $startedProcesses) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
        }
        catch { $cleanupErrors.Add('No se pudo cerrar un proceso de usuario temporal.') }
        try { $process.Dispose() } catch { }
    }

    if ($systemTaskName) {
        try { Unregister-ScheduledTask -TaskName $systemTaskName -Confirm:$false -ErrorAction SilentlyContinue | Out-Null }
        catch { $cleanupErrors.Add('No se pudo eliminar la tarea SYSTEM temporal.') }
    }

    foreach ($credential in $credentials.Values) {
        try { $credential.Password.Dispose() } catch { }
    }
    $credentials.Clear()

    foreach ($sid in $createdSids) {
        try {
            $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'" -ErrorAction Stop
            if ($profile -and $profile.Loaded) {
                $deadline = [DateTime]::UtcNow.AddSeconds(10)
                do {
                    Start-Sleep -Milliseconds 250
                    $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'" -ErrorAction Stop
                } while ($profile -and $profile.Loaded -and [DateTime]::UtcNow -lt $deadline)
            }
            if ($profile -and $profile.Loaded) { throw 'The temporary user profile remains loaded.' }
            if ($profile) { Remove-CimInstance -InputObject $profile -ErrorAction Stop }
        }
        catch { $cleanupErrors.Add('No se pudo retirar un perfil local temporal.') }
    }

    foreach ($userName in $createdUsers) {
        try { Remove-LocalUser -Name $userName -ErrorAction Stop }
        catch { $cleanupErrors.Add('No se pudo eliminar una cuenta local temporal.') }
    }

    if ($dnsSnapshotCaptured) {
        try {
            $dnsSnapshotAfter = Get-DnsAdapterSnapshot
            if ($dnsSnapshotAfter -cne $dnsSnapshotBefore) {
                $failed = $true
                Write-Host 'FAIL: cambiaron los servidores DNS de adaptadores durante el experimento.'
            }
            else {
                Write-Host 'PASS: los servidores DNS de adaptadores permanecieron intactos.'
            }
        }
        catch { $cleanupErrors.Add('No se pudo verificar el estado DNS de adaptadores al finalizar.') }
    }

    if ($tempRootCreated -and (Test-Path -LiteralPath $tempRoot)) {
        try {
            $resolvedTempRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $tempRoot).Path)
            if (-not $resolvedTempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'The temporary directory resolved outside RUNNER_TEMP.'
            }
            Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force -ErrorAction Stop
        }
        catch { $cleanupErrors.Add('No se pudo eliminar la carpeta temporal del experimento.') }
    }
}

if ($cleanupErrors.Count -gt 0) {
    $failed = $true
    Write-Host "DIAG phase=cleanup category=cleanup_failed count=$($cleanupErrors.Count)"
    Write-Host 'FAIL: la limpieza de perfiles, cuentas o procesos temporales no quedó completa.'
}

$summary = @(
    '## Experimento VPNv2 User + NRPT persistente'
    ''
    '- Runner: Windows hospedado y descartable; el worker WMI Bridge exige contexto SYSTEM y usa el SID de una cuenta temporal concreta.'
    '- Solo la regla para el sufijo aleatorio `.ci-<guid>.invalid` apunta a `127.0.0.1`; no se instala regla raíz ni se conecta el túnel.'
    '- `Resolve-DnsName` en la cuenta objetivo debe recibir un centinela de un DNS falso unido a loopback con el perfil VPN desconectado; una cuenta control no debe ver el perfil ni la regla efectiva.'
    '- El worker elimina el perfil por el mismo WMI Bridge/SID; se comprueban ausencia del perfil/NRPT y que DNS de adaptadores no haya cambiado.'
    '- No cambia DNS de NIC, rutas, firewall, hosts ni el resolver predeterminado. El sufijo `.invalid` es aleatorio y la respuesta esperada solo existe en el DNS local de prueba.'
    '- Si el runner no permite SYSTEM o no tiene `MDM_VPNv2_01`, el experimento falla explícitamente y no usa una ruta alternativa.'
) -join [Environment]::NewLine
if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
    try { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $summary -Encoding utf8 }
    catch { Write-Host 'DIAG phase=summary category=write_failed' }
}

if ($failed) { exit 1 }
Write-Host 'PASS: VPNv2 User + NRPT persistente resolvió por loopback para un SID; aislamiento y cleanup verificados.'
