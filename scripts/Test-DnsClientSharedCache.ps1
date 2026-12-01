param(
    [Parameter(Mandatory = $true)]
    [string] $ProbePath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$phase = 'preflight'
$failed = $false
$cleanupErrors = [System.Collections.Generic.List[string]]::new()
$createdUsers = [System.Collections.Generic.List[string]]::new()
$createdSids = [System.Collections.Generic.List[string]]::new()
$credentials = @{}
$processes = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$serverProcess = $null
$dnsSnapshot = $null
$dnsSnapshotCaptured = $false
$dnsMutationAttempted = $false
$tempRootCreated = $false
$tempRoot = $null
$runnerTempPath = $null
$runnerTempPrefix = $null
$serverFiles = $null
$probeResult = 'inconclusive'
$failureCategory = $null

function ConvertTo-CanonicalAddressList {
    param([AllowNull()][string[]] $Values)
    @($Values | ForEach-Object { [string]$_ } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Split-DnsAddressText {
    param([AllowNull()][string] $Value)
    if ([string]::IsNullOrWhiteSpace($Value)) { return @() }
    @($Value -split '[,;\s]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
}

function Test-AddressListEqual {
    param([string[]] $Left, [string[]] $Right)
    if ($Left.Count -ne $Right.Count) { return $false }
    for ($index = 0; $index -lt $Left.Count; $index++) {
        if (-not [string]::Equals($Left[$index], $Right[$index], [StringComparison]::OrdinalIgnoreCase)) { return $false }
    }
    return $true
}

function Get-RegistryString {
    param([Microsoft.Win32.RegistryKey] $Key, [string] $Name)
    $value = $Key.GetValue($Name, $null, [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames)
    if ($null -eq $value) { return '' }
    [string]$value
}

function Get-ActiveDnsAddresses {
    param([int] $InterfaceIndex, [string] $AddressFamily)
    $entry = Get-DnsClientServerAddress -InterfaceIndex $InterfaceIndex -AddressFamily $AddressFamily -ErrorAction Stop |
        Select-Object -First 1
    if (-not $entry) { return @() }
    ConvertTo-CanonicalAddressList -Values @($entry.ServerAddresses)
}

function Get-Ipv4DnsSnapshot {
    param([int] $InterfaceIndex)

    $adapter = Get-NetAdapter -InterfaceIndex $InterfaceIndex -ErrorAction Stop
    if ($adapter.Status -ne 'Up') { throw 'selected_adapter_not_up' }
    $ipInterface = Get-NetIPInterface -InterfaceIndex $InterfaceIndex -AddressFamily IPv4 -ErrorAction Stop |
        Select-Object -First 1
    if (-not $ipInterface) { throw 'selected_ipv4_interface_missing' }

    $guid = ([string]$adapter.InterfaceGuid).Trim('{}')
    if ($guid -notmatch '^[0-9a-fA-F-]{36}$') { throw 'selected_adapter_guid_invalid' }
    $registryPath = "HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters\Interfaces\{$guid}"
    $registryKey = Get-Item -LiteralPath $registryPath -ErrorAction Stop
    try {
        $staticText = Get-RegistryString -Key $registryKey -Name 'NameServer'
        $dhcpText = Get-RegistryString -Key $registryKey -Name 'DhcpNameServer'
    }
    finally { $registryKey.Dispose() }

    $staticAddresses = Split-DnsAddressText -Value $staticText
    $dhcpAddresses = Split-DnsAddressText -Value $dhcpText
    $activeAddresses = Get-ActiveDnsAddresses -InterfaceIndex $InterfaceIndex -AddressFamily 'IPv4'
    if ($staticAddresses.Count -gt 0) {
        $mode = 'static'
        $sourceAddresses = $staticAddresses
    }
    elseif ($dhcpAddresses.Count -gt 0 -and [string]$ipInterface.Dhcp -eq 'Enabled') {
        $mode = 'dhcp'
        $sourceAddresses = $dhcpAddresses
    }
    else {
        throw 'selected_dns_source_unrecognized'
    }

    if ($activeAddresses.Count -eq 0 -or -not (Test-AddressListEqual -Left $activeAddresses -Right $sourceAddresses)) {
        throw 'selected_dns_source_mismatch'
    }

    foreach ($address in $sourceAddresses) {
        $parsed = $null
        if (-not [Net.IPAddress]::TryParse($address, [ref]$parsed) -or $parsed.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
            throw 'selected_dns_address_not_ipv4'
        }
    }

    [pscustomobject]@{
        InterfaceIndex = $InterfaceIndex
        InterfaceGuid = $guid
        Mode = $mode
        StaticAddresses = @($staticAddresses)
        DhcpAddresses = @($dhcpAddresses)
        ActiveAddresses = @($activeAddresses)
        DhcpIpMode = [string]$ipInterface.Dhcp
        Ipv6Addresses = @(Get-ActiveDnsAddresses -InterfaceIndex $InterfaceIndex -AddressFamily 'IPv6')
    }
}

function Get-AllIpv4DnsSnapshot {
    @(
        Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction Stop |
            Sort-Object InterfaceIndex |
            ForEach-Object {
                [pscustomobject]@{
                    InterfaceIndex = [int]$_.InterfaceIndex
                    ServerAddresses = @(ConvertTo-CanonicalAddressList -Values @($_.ServerAddresses))
                }
            }
    )
}

function Get-OtherUpAdaptersWithDns {
    param([int] $SelectedInterfaceIndex)
    $upIndices = @(
        Get-NetAdapter -ErrorAction Stop |
            Where-Object { $_.Status -eq 'Up' -and [int]$_.InterfaceIndex -ne $SelectedInterfaceIndex } |
            ForEach-Object { [int]$_.InterfaceIndex }
    )
    @(
        Get-DnsClientServerAddress -AddressFamily IPv4 -ErrorAction Stop |
            Where-Object { [int]$_.InterfaceIndex -in $upIndices -and @($_.ServerAddresses).Count -gt 0 } |
            Select-Object -ExpandProperty InterfaceIndex -Unique
    )
}

function Get-Udp53ConflictCategory {
    param([object[]] $Endpoints)
    $hasWildcard = $false
    $hasTargetLoopback = $false
    foreach ($endpoint in $Endpoints) {
        $address = $null
        try { $address = [Net.IPAddress]::Parse([string]$endpoint.LocalAddress) }
        catch { continue }
        if ($address.IsIPv4MappedToIPv6) { $address = $address.MapToIPv4() }
        if ($address.AddressFamily -eq [Net.Sockets.AddressFamily]::InterNetwork) {
            if ($address.Equals([Net.IPAddress]::Any)) { $hasWildcard = $true }
            elseif ($address.Equals([Net.IPAddress]::Loopback)) { $hasTargetLoopback = $true }
        }
    }
    if ($hasWildcard) { return 'udp53_ipv4_wildcard_in_use' }
    if ($hasTargetLoopback) { return 'udp53_loopback_in_use' }
    return $null
}

function Get-SafeProbeFailureCategory {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $null }
    try { $lines = [IO.File]::ReadAllLines($Path) }
    catch { return $null }
    if ($lines.Count -ne 1) { return $null }
    if ($lines[0] -match '^DNS-CACHE-PROBE-FAIL category=(udp53_address_in_use|udp53_access_denied|socket|access_denied|invalid_dns_reply|invalid_argument|io|unexpected)$') {
        switch ($Matches[1]) {
            'udp53_address_in_use' { return 'udp53_bind_address_in_use' }
            'udp53_access_denied' { return 'udp53_bind_access_denied' }
            'socket' { return 'probe_socket_error' }
            'access_denied' { return 'probe_access_denied' }
            'invalid_dns_reply' { return 'invalid_dns_reply' }
            'invalid_argument' { return 'invalid_argument' }
            'io' { return 'probe_io_error' }
            default { return 'probe_unexpected_error' }
        }
    }
    return $null
}

function Get-SafeExceptionCategory {
    param([Exception] $Exception)
    if ($Exception -is [Net.Sockets.SocketException]) {
        switch ($Exception.SocketErrorCode) {
            ([Net.Sockets.SocketError]::AddressAlreadyInUse) { return 'udp53_bind_address_in_use' }
            ([Net.Sockets.SocketError]::AccessDenied) { return 'udp53_bind_access_denied' }
            default { return 'socket_error' }
        }
    }
    switch ($Exception.GetType().Name) {
        'UnauthorizedAccessException' { 'access_denied' }
        'IOException' { 'io_error' }
        'CommandNotFoundException' { 'command_unavailable' }
        'InvalidOperationException' { 'invalid_operation' }
        'ArgumentException' { 'invalid_argument' }
        'RuntimeException' { 'operation_failed' }
        default { 'unexpected' }
    }
}

function Invoke-Netsh {
    param([Parameter(Mandatory = $true)][string[]] $Arguments)
    $netshPath = Join-Path $env:SystemRoot 'System32\netsh.exe'
    if (-not (Test-Path -LiteralPath $netshPath -PathType Leaf)) { throw 'netsh_unavailable' }
    $null = & $netshPath @Arguments 1>$null 2>$null
    if ($LASTEXITCODE -ne 0) { throw 'netsh_configuration_failed' }
}

function Set-TestDnsServer {
    param([int] $InterfaceIndex)
    Invoke-Netsh -Arguments @('interface', 'ipv4', 'set', 'dnsservers', "name=$InterfaceIndex", 'source=static', 'address=none', 'validate=no')
    Invoke-Netsh -Arguments @('interface', 'ipv4', 'add', 'dnsservers', "name=$InterfaceIndex", 'address=127.0.0.1', 'index=1', 'validate=no')
}

function Restore-DnsServer {
    param([Parameter(Mandatory = $true)] $Snapshot)
    $interfaceIndex = [int]$Snapshot.InterfaceIndex
    if ($Snapshot.Mode -eq 'dhcp') {
        Invoke-Netsh -Arguments @('interface', 'ipv4', 'set', 'dnsservers', "name=$interfaceIndex", 'source=dhcp')
        return
    }

    if ($Snapshot.Mode -ne 'static' -or @($Snapshot.StaticAddresses).Count -eq 0) {
        throw 'dns_snapshot_not_restorable'
    }
    Invoke-Netsh -Arguments @('interface', 'ipv4', 'set', 'dnsservers', "name=$interfaceIndex", 'source=static', 'address=none', 'validate=no')
    for ($index = 0; $index -lt @($Snapshot.StaticAddresses).Count; $index++) {
        $position = $index + 1
        Invoke-Netsh -Arguments @(
            'interface', 'ipv4', 'add', 'dnsservers', "name=$interfaceIndex",
            "address=$($Snapshot.StaticAddresses[$index])", "index=$position", 'validate=no'
        )
    }
}

function Get-ResultFromProbeOutput {
    param([string] $Path)
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { $script:failureCategory = 'query_output_missing'; throw 'query_output_missing' }
    $lines = [IO.File]::ReadAllLines($Path)
    if ($lines.Count -ne 2 -or $lines[0] -cne 'CACHE_PROBE_IDENTITY=ok') {
        $script:failureCategory = 'query_output_invalid'
        throw 'query_output_invalid'
    }
    $answerLine = [string]$lines[1]
    if ($answerLine -notmatch '^CACHE_PROBE_ANSWERS=(.+)$') { $script:failureCategory = 'query_output_invalid'; throw 'query_output_invalid' }
    $addresses = @($Matches[1] -split ',' | Where-Object { $_ })
    if ($addresses.Count -eq 0) { $script:failureCategory = 'query_answers_missing'; throw 'query_answers_missing' }
    [pscustomobject]@{ Addresses = $addresses; HasFirstIpv4 = $addresses -contains '192.0.2.11'; HasSecondIpv4 = $addresses -contains '192.0.2.22' }
}

function Get-DnsServerLogLines {
    param([Parameter(Mandatory = $true)][string] $Path)
    $deadline = [DateTime]::UtcNow.AddSeconds(2)
    do {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return @() }
        try { return @([IO.File]::ReadAllLines($Path)) }
        catch [IO.IOException] { Start-Sleep -Milliseconds 50 }
    } while ([DateTime]::UtcNow -lt $deadline)
    $script:failureCategory = 'server_log_unavailable'
    throw 'server_log_unavailable'
}

function Wait-ForDnsServerLogLine {
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [Parameter(Mandatory = $true)][string] $ExpectedLine,
        [int] $TimeoutSeconds = 5
    )
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    do {
        $lines = Get-DnsServerLogLines -Path $Path
        if (@($lines | Where-Object { $_ -ceq $ExpectedLine }).Count -gt 0) { return $true }
        Start-Sleep -Milliseconds 50
    } while ([DateTime]::UtcNow -lt $deadline)
    return $false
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

function Wait-ForProcess {
    param(
        [Parameter(Mandatory = $true)][System.Diagnostics.Process] $Process,
        [Parameter(Mandatory = $true)][string] $StderrPath,
        [int] $TimeoutSeconds = 35
    )
    if (-not $Process.WaitForExit($TimeoutSeconds * 1000)) {
        try { Stop-Process -Id $Process.Id -Force -ErrorAction SilentlyContinue } catch { }
        $script:failureCategory = 'probe_process_timeout'
        throw 'probe_process_timeout'
    }
    $Process.Refresh()
    if ($Process.ExitCode -ne 0) {
        $script:failureCategory = Get-SafeProbeFailureCategory -Path $StderrPath
        if (-not $script:failureCategory) { $script:failureCategory = 'probe_process_failed' }
        throw 'probe_process_failed'
    }
}

try {
    $phase = 'runner_guard'
    if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
        [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP) -or [Environment]::OSVersion.Platform -ne [PlatformID]::Win32NT) {
        throw 'hosted_windows_runner_required'
    }
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) { throw 'runner_admin_required' }

    $phase = 'probe_path'
    $resolvedProbe = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $ProbePath -ErrorAction Stop).Path)
    $runnerTempPath = [IO.Path]::GetFullPath($env:RUNNER_TEMP)
    $runnerTempPrefix = $runnerTempPath.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
    if (-not $resolvedProbe.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolvedProbe) -ine 'DnsClientSharedCacheProbe.exe') { throw 'probe_outside_runner_temp' }

    $phase = 'select_adapter'
    $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop)
    if ($routes.Count -eq 0) { throw 'default_ipv4_route_missing' }
    $routeCandidates = foreach ($route in $routes) {
        $ipInterface = Get-NetIPInterface -InterfaceIndex ([int]$route.InterfaceIndex) -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($ipInterface) {
            [pscustomobject]@{
                InterfaceIndex = [int]$route.InterfaceIndex
                Metric = [int]$route.RouteMetric + [int]$ipInterface.InterfaceMetric
                RouteState = [string]$route.State
            }
        }
    }
    $routeCandidates = @($routeCandidates | Sort-Object Metric, InterfaceIndex)
    if ($routeCandidates.Count -eq 0) { throw 'default_ipv4_route_invalid' }
    $minimumMetric = [int]$routeCandidates[0].Metric
    if (@($routeCandidates | Where-Object { $_.Metric -eq $minimumMetric } | Select-Object -ExpandProperty InterfaceIndex -Unique).Count -ne 1) {
        throw 'default_ipv4_route_ambiguous'
    }
    $selectedIndex = [int]$routeCandidates[0].InterfaceIndex
    $dnsSnapshot = Get-Ipv4DnsSnapshot -InterfaceIndex $selectedIndex
    $dnsSnapshotCaptured = $true
    if (@(Get-OtherUpAdaptersWithDns -SelectedInterfaceIndex $selectedIndex).Count -gt 0) {
        throw 'other_active_adapter_has_ipv4_dns'
    }
    $allDnsBefore = Get-AllIpv4DnsSnapshot

    $phase = 'server_port'
    $udp53Endpoints = @(Get-NetUDPEndpoint -LocalPort 53 -ErrorAction SilentlyContinue)
    $failureCategory = Get-Udp53ConflictCategory -Endpoints $udp53Endpoints
    if ($failureCategory) { throw 'loopback_dns_port_conflict' }

    $phase = 'temp_workspace'
    $runId = [Guid]::NewGuid().ToString('N')
    $tempRoot = [IO.Path]::GetFullPath((Join-Path $runnerTempPath "nextdns-dns-cache-$runId"))
    if (-not $tempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $tempRoot)) {
        throw 'temp_workspace_invalid'
    }
    New-Item -ItemType Directory -Path $tempRoot -ErrorAction Stop | Out-Null
    $tempRootCreated = $true
    $queryName = "ndm-$runId.invalid"
    $serverFiles = [pscustomobject]@{
        Ready = Join-Path $tempRoot 'server.ready'
        Stop = Join-Path $tempRoot 'server.stop'
        Switch = Join-Path $tempRoot 'server.switch'
        Log = Join-Path $tempRoot 'server.log'
        Stdout = Join-Path $tempRoot 'server.stdout'
        Stderr = Join-Path $tempRoot 'server.stderr'
    }

    $phase = 'create_accounts'
    $suffix = $runId.Substring(0, 10)
    $userNames = @("ndsc1_$suffix", "ndsc2_$suffix")
    $labels = @('A', 'B')
    $localUsersGroup = Get-LocalGroup | Where-Object { $_.SID.Value -eq 'S-1-5-32-545' } | Select-Object -First 1
    if (-not $localUsersGroup) { throw 'local_users_group_missing' }
    foreach ($index in 0..1) {
        $userName = $userNames[$index]
        $passwordText = New-TemporaryPassword
        $securePassword = ConvertTo-SecureString -String $passwordText -AsPlainText -Force
        try {
            $user = New-LocalUser -Name $userName -Password $securePassword -AccountNeverExpires `
                -PasswordNeverExpires -UserMayNotChangePassword -Description 'Ephemeral DNS cache probe account'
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
    if ($createdSids.Count -ne 2 -or $createdSids[0] -eq $createdSids[1]) { throw 'temporary_accounts_not_distinct' }

    $phase = 'start_fake_dns'
    $serverProcess = Start-ProbeProcess -FilePath $resolvedProbe -Arguments @(
        '--server', $queryName, $serverFiles.Switch, $serverFiles.Ready, $serverFiles.Stop, $serverFiles.Log
    ) -StdoutPath $serverFiles.Stdout -StderrPath $serverFiles.Stderr
    $deadline = [DateTime]::UtcNow.AddSeconds(15)
    while (-not (Test-Path -LiteralPath $serverFiles.Ready) -and [DateTime]::UtcNow -lt $deadline) {
        $serverProcess.Refresh()
        if ($serverProcess.HasExited) {
            $failureCategory = Get-SafeProbeFailureCategory -Path $serverFiles.Stderr
            throw 'fake_dns_server_failed_to_start'
        }
        Start-Sleep -Milliseconds 200
    }
    if (-not (Test-Path -LiteralPath $serverFiles.Ready)) {
        $serverProcess.Refresh()
        if ($serverProcess.HasExited) { $failureCategory = Get-SafeProbeFailureCategory -Path $serverFiles.Stderr }
        if (-not $failureCategory) { $failureCategory = 'fake_dns_ready_timeout' }
        throw 'fake_dns_server_ready_timeout'
    }

    $phase = 'set_temporary_ipv4_dns'
    $dnsMutationAttempted = $true
    Set-TestDnsServer -InterfaceIndex $selectedIndex
    $temporaryAddresses = Get-ActiveDnsAddresses -InterfaceIndex $selectedIndex -AddressFamily 'IPv4'
    if (-not (Test-AddressListEqual -Left $temporaryAddresses -Right @('127.0.0.1'))) { throw 'temporary_dns_not_applied' }
    $temporaryIpv6Addresses = Get-ActiveDnsAddresses -InterfaceIndex $selectedIndex -AddressFamily 'IPv6'
    if (-not (Test-AddressListEqual -Left $temporaryIpv6Addresses -Right $dnsSnapshot.Ipv6Addresses)) { throw 'ipv6_dns_changed' }

    $queryPaths = @{}
    foreach ($label in $labels) {
        $queryPaths[$label] = [pscustomobject]@{
            Stdout = Join-Path $tempRoot "query-$label.stdout"
            Stderr = Join-Path $tempRoot "query-$label.stderr"
        }
    }

    $phase = 'query_account_a'
    $processA = Start-ProbeProcess -FilePath $resolvedProbe -Arguments @('--query', $queryName, $createdSids[0]) `
        -StdoutPath $queryPaths.A.Stdout -StderrPath $queryPaths.A.Stderr -Credential $credentials.A
    $processes.Add($processA)
    Wait-ForProcess -Process $processA -StderrPath $queryPaths.A.Stderr
    $answerA = Get-ResultFromProbeOutput -Path $queryPaths.A.Stdout
    if (-not [string]::IsNullOrWhiteSpace([IO.File]::ReadAllText($queryPaths.A.Stderr)) -or -not $answerA.HasFirstIpv4) {
        $failureCategory = 'account_a_answer_invalid'
        throw 'account_a_answer_invalid'
    }
    if (-not (Wait-ForDnsServerLogLine -Path $serverFiles.Log -ExpectedLine 'before;A')) {
        $failureCategory = 'fake_dns_query_log_not_observed'
        throw 'fake_dns_did_not_receive_a_query'
    }

    $phase = 'switch_dns_answer'
    [IO.File]::WriteAllText($serverFiles.Switch, 'switch', [Text.Encoding]::ASCII)

    $phase = 'query_account_b'
    $processB = Start-ProbeProcess -FilePath $resolvedProbe -Arguments @('--query', $queryName, $createdSids[1]) `
        -StdoutPath $queryPaths.B.Stdout -StderrPath $queryPaths.B.Stderr -Credential $credentials.B
    $processes.Add($processB)
    Wait-ForProcess -Process $processB -StderrPath $queryPaths.B.Stderr
    $answerB = Get-ResultFromProbeOutput -Path $queryPaths.B.Stdout
    if (-not [string]::IsNullOrWhiteSpace([IO.File]::ReadAllText($queryPaths.B.Stderr))) {
        $failureCategory = 'account_b_query_error_output'
        throw 'account_b_query_error_output'
    }
    Start-Sleep -Milliseconds 250

    $serverLinesAfterB = Get-DnsServerLogLines -Path $serverFiles.Log
    $queriesAfterSwitch = @($serverLinesAfterB | Where-Object { $_ -ceq 'after;A' }).Count
    if ($answerB.HasFirstIpv4 -and -not $answerB.HasSecondIpv4 -and $queriesAfterSwitch -eq 0) {
        $probeResult = 'shared_cache_observed'
        Write-Host 'RESULT: la cuenta B recibió el centinela A sin una nueva consulta IPv4 al DNS de prueba.'
    }
    elseif ($answerB.HasSecondIpv4 -and $queriesAfterSwitch -gt 0) {
        $probeResult = 'separate_or_uncached'
        Write-Host 'RESULT: la cuenta B obtuvo el nuevo centinela del DNS de prueba; no se observó reutilización de esa entrada A.'
    }
    else {
        $failureCategory = 'cache_result_inconsistent'
        throw 'cache_result_inconsistent'
    }
}
catch {
    $failed = $true
    $category = if ($failureCategory) { $failureCategory } else { Get-SafeExceptionCategory -Exception $_.Exception }
    Write-Host "DIAG phase=$phase category=$category"
    Write-Host 'FAIL: el experimento de caché DNS no pudo completar o validar esta ejecución.'
}
finally {
    $phase = 'cleanup'
    if ($serverFiles -and $serverFiles.Stop) {
        try { [IO.File]::WriteAllText($serverFiles.Stop, 'stop', [Text.Encoding]::ASCII) } catch { }
    }
    foreach ($process in $processes) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
        }
        catch { $cleanupErrors.Add('query_process_cleanup_failed') }
        try { $process.Dispose() } catch { }
    }
    if ($serverProcess) {
        try {
            $serverProcess.Refresh()
            if (-not $serverProcess.HasExited -and -not $serverProcess.WaitForExit(3000)) {
                Stop-Process -Id $serverProcess.Id -Force -ErrorAction SilentlyContinue
            }
        }
        catch { $cleanupErrors.Add('fake_dns_cleanup_failed') }
        try { $serverProcess.Dispose() } catch { }
    }

    foreach ($credential in $credentials.Values) {
        try { $credential.Password.Dispose() } catch { }
    }
    $credentials.Clear()

    if ($dnsMutationAttempted -and $dnsSnapshotCaptured) {
        try {
            Restore-DnsServer -Snapshot $dnsSnapshot
            $restored = Get-Ipv4DnsSnapshot -InterfaceIndex $dnsSnapshot.InterfaceIndex
            if ($restored.Mode -ne $dnsSnapshot.Mode -or
                -not (Test-AddressListEqual -Left $restored.ActiveAddresses -Right $dnsSnapshot.ActiveAddresses) -or
                -not (Test-AddressListEqual -Left $restored.Ipv6Addresses -Right $dnsSnapshot.Ipv6Addresses) -or
                $restored.DhcpIpMode -ne $dnsSnapshot.DhcpIpMode) {
                throw 'dns_restore_verification_failed'
            }
            $allDnsAfter = Get-AllIpv4DnsSnapshot
            $allOtherIndices = @(
                @($allDnsBefore.InterfaceIndex) + @($allDnsAfter.InterfaceIndex) |
                    Where-Object { [int]$_ -ne $dnsSnapshot.InterfaceIndex } |
                    Sort-Object -Unique
            )
            $otherChanges = @($allOtherIndices | Where-Object {
                $index = [int]$_
                $before = $allDnsBefore | Where-Object { $_.InterfaceIndex -eq $index } | Select-Object -First 1
                $after = $allDnsAfter | Where-Object { $_.InterfaceIndex -eq $index } | Select-Object -First 1
                if ($before -and $after) {
                    -not (Test-AddressListEqual -Left $before.ServerAddresses -Right $after.ServerAddresses)
                }
                else { $true }
            })
            if ($otherChanges.Count -gt 0) { throw 'other_dns_adapter_changed' }
            Write-Host "PASS: se restauraron DNS IPv4 ($($dnsSnapshot.Mode)), DNS IPv6 y DHCP/estática original de la interfaz; otras interfaces no cambiaron."
        }
        catch {
            $failed = $true
            $cleanupErrors.Add('dns_restore_or_verification_failed')
            Write-Host 'FAIL: no se pudo verificar la restauración íntegra de la configuración DNS del runner.'
        }
    }

    foreach ($sid in $createdSids) {
        try {
            $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'" -ErrorAction Stop
            if ($profile -and $profile.Loaded) { throw 'temporary_profile_still_loaded' }
            if ($profile) { Remove-CimInstance -InputObject $profile -ErrorAction Stop }
        }
        catch { $cleanupErrors.Add('temporary_profile_cleanup_failed') }
    }
    foreach ($userName in $createdUsers) {
        try { Remove-LocalUser -Name $userName -ErrorAction Stop }
        catch { $cleanupErrors.Add('temporary_account_cleanup_failed') }
    }

    if ($tempRootCreated -and (Test-Path -LiteralPath $tempRoot)) {
        try {
            $resolvedTempRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $tempRoot).Path)
            if (-not $resolvedTempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase)) { throw 'temp_cleanup_outside_runner_temp' }
            Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force -ErrorAction Stop
        }
        catch { $cleanupErrors.Add('temp_cleanup_failed') }
    }

    $summary = @(
        '## Probe de caché DNS entre dos cuentas de Windows'
        ''
        "- Resultado del probe: **$probeResult**."
        '- Cambió temporalmente solo el DNS IPv4 de la interfaz predeterminada del runner hospedado; el servidor falso escuchó en loopback y se restauró el origen (DHCP/estático), la lista IPv4, DNS IPv6 y la configuración DHCP de IP.'
        '- La cuenta A y la cuenta B consultaron secuencialmente el mismo nombre `.invalid` mediante el resolver predeterminado de Windows. Tras A, el servidor cambió el centinela para detectar si B generó una consulta de red.'
        '- Usa dos procesos con SID distintos; no crea dos sesiones interactivas WTS ni demuestra aislamiento de NextDNS Manager, DoH propio, tráfico directo, caché por sesión o comportamiento fuera del runner Windows hospedado.'
        '- No se escriben nombres de cuentas, SID, direcciones de interfaces ni remitentes DNS en el resumen.'
    ) -join [Environment]::NewLine
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
        try { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $summary -Encoding utf8 }
        catch { $cleanupErrors.Add('summary_write_failed') }
    }
}

if ($cleanupErrors.Count -gt 0) {
    $failed = $true
    Write-Host "DIAG phase=cleanup category=cleanup_failed count=$($cleanupErrors.Count)"
}
if ($failed) { exit 1 }
Write-Host 'PASS: probe finalizado y configuración DNS verificada/restaurada.'
