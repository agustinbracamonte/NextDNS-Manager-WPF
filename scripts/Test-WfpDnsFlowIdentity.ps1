param(
    [Parameter(Mandatory = $true)]
    [string] $ProbePath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$createdUsers = [System.Collections.Generic.List[string]]::new()
$createdSids = [System.Collections.Generic.List[string]]::new()
$credentials = @{}
$queryProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$serverProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$workerRecords = [System.Collections.Generic.List[object]]::new()
$cleanupErrors = [System.Collections.Generic.List[string]]::new()
$tempRoot = $null
$tempRootCreated = $false
$runnerTempPrefix = $null
$auditPolicyBefore = $null
$auditPolicyCaptured = $false
$auditPolicyChanged = $false
$auditPrivilegeLease = $null
$dnsSnapshotBefore = $null
$dnsSnapshotCaptured = $false
$failed = $false
$phase = 'preflight'
$failureStage = $null
$failureCategory = $null
$probeResults = [System.Collections.Generic.List[string]]::new()

$auditNative = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;

public static class NextDnsWfpAuditPolicy
{
    [StructLayout(LayoutKind.Sequential)]
    public struct Information
    {
        public Guid AuditSubCategoryGuid;
        public uint AuditingInformation;
        public Guid AuditCategoryGuid;
    }

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.U1)]
    private static extern bool AuditQuerySystemPolicy([In] Guid[] subCategoryGuids, uint policyCount, out IntPtr policy);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.U1)]
    private static extern bool AuditSetSystemPolicy([In] Information[] policy, uint policyCount);

    [DllImport("advapi32.dll")]
    private static extern void AuditFree(IntPtr buffer);

    public static Information Query(Guid subCategory)
    {
        IntPtr buffer = IntPtr.Zero;
        if (!AuditQuerySystemPolicy(new[] { subCategory }, 1, out buffer))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "AuditQuerySystemPolicy failed.");
        try { return Marshal.PtrToStructure<Information>(buffer); }
        finally { AuditFree(buffer); }
    }

    public static void Set(Information policy)
    {
        if (!AuditSetSystemPolicy(new[] { policy }, 1))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "AuditSetSystemPolicy failed.");
    }
}

public static class NextDnsWfpPrivilegeScope
{
    private const uint TokenAdjustPrivileges = 0x0020;
    private const uint TokenQuery = 0x0008;
    private const uint SePrivilegeEnabled = 0x00000002;
    private const int ErrorNotAllAssigned = 1300;

    [StructLayout(LayoutKind.Sequential)]
    public struct Luid
    {
        public uint LowPart;
        public int HighPart;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct LuidAndAttributes
    {
        public Luid Luid;
        public uint Attributes;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct TokenPrivileges
    {
        public uint PrivilegeCount;
        public LuidAndAttributes Privilege;
    }

    public sealed class Lease : IDisposable
    {
        private IntPtr _token;
        private TokenPrivileges _previous;

        internal Lease(IntPtr token, TokenPrivileges previous)
        {
            _token = token;
            _previous = previous;
        }

        public void Dispose()
        {
            if (_token == IntPtr.Zero) return;
            try
            {
                if (_previous.PrivilegeCount > 0)
                {
                    RestorePreviousState(_token, ref _previous);
                }
            }
            finally
            {
                CloseHandle(_token);
                _token = IntPtr.Zero;
            }
        }
    }

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseHandle(IntPtr handle);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool OpenProcessToken(IntPtr processHandle, uint desiredAccess, out IntPtr tokenHandle);

    [DllImport("advapi32.dll", EntryPoint = "LookupPrivilegeValueW", CharSet = CharSet.Unicode, ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LookupPrivilegeValue(string systemName, string name, out Luid luid);

    [DllImport("advapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool AdjustTokenPrivileges(IntPtr tokenHandle, bool disableAllPrivileges, ref TokenPrivileges newState, uint bufferLength, IntPtr previousState, out uint returnLength);

    private static void RestorePreviousState(IntPtr token, ref TokenPrivileges previous)
    {
        if (previous.PrivilegeCount == 0) return;
        Marshal.SetLastPInvokeError(0);
        if (!AdjustTokenPrivileges(token, false, ref previous, 0, IntPtr.Zero, out _))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not restore the process privilege state.");
        int error = Marshal.GetLastWin32Error();
        if (error != 0)
            throw new Win32Exception(error, "Could not restore the process privilege state.");
    }

    public static Lease EnableSeSecurity()
    {
        if (!LookupPrivilegeValue(null, "SeSecurityPrivilege", out Luid luid))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not resolve SeSecurityPrivilege.");

        if (!OpenProcessToken(GetCurrentProcess(), TokenAdjustPrivileges | TokenQuery, out IntPtr token))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not open the runner process token.");

        var requested = new TokenPrivileges
        {
            PrivilegeCount = 1,
            Privilege = new LuidAndAttributes { Luid = luid, Attributes = SePrivilegeEnabled }
        };
        IntPtr previousBuffer = Marshal.AllocHGlobal(Marshal.SizeOf<TokenPrivileges>());
        try
        {
            Marshal.StructureToPtr(default(TokenPrivileges), previousBuffer, false);
            Marshal.SetLastPInvokeError(0);
            if (!AdjustTokenPrivileges(token, false, ref requested, (uint)Marshal.SizeOf<TokenPrivileges>(), previousBuffer, out _))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "Could not enable SeSecurityPrivilege for this runner process.");

            int error = Marshal.GetLastWin32Error();
            TokenPrivileges previous = Marshal.PtrToStructure<TokenPrivileges>(previousBuffer);
            if (error != 0)
            {
                RestorePreviousState(token, ref previous);
                if (error == ErrorNotAllAssigned)
                    throw new Win32Exception(error, "The runner token does not contain SeSecurityPrivilege.");
                throw new Win32Exception(error, "Could not enable SeSecurityPrivilege for this runner process.");
            }

            return new Lease(token, previous);
        }
        catch
        {
            CloseHandle(token);
            throw;
        }
        finally
        {
            Marshal.FreeHGlobal(previousBuffer);
        }
    }
}
'@
Add-Type -TypeDefinition $auditNative -Language CSharp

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
        [PSCredential] $Credential
    )
    $options = @{
        FilePath = $FilePath
        ArgumentList = ($Arguments | ForEach-Object { ConvertTo-ProcessArgument ([string]$_) }) -join ' '
        WindowStyle = 'Hidden'
        PassThru = $true
        ErrorAction = 'Stop'
    }
    if ($Credential) { $options.Credential = $Credential }
    Start-Process @options
}

function Wait-ForMarker {
    param(
        [Parameter(Mandatory = $true)][string] $Path,
        [Parameter(Mandatory = $true)][System.Diagnostics.Process] $Process,
        [int] $TimeoutSeconds = 30
    )
    $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
    while ([DateTime]::UtcNow -lt $deadline) {
        if (Test-Path -LiteralPath $Path -PathType Leaf) { return [IO.File]::ReadAllText($Path) }
        try {
            $Process.Refresh()
            if ($Process.HasExited) { throw 'A temporary probe exited before its ready marker.' }
        }
        catch { throw 'A temporary probe exited before its ready marker.' }
        Start-Sleep -Milliseconds 100
    }
    throw 'A temporary probe did not reach its ready marker in time.'
}

function Get-ProcessOwnerSid {
    param([Parameter(Mandatory = $true)][int] $ProcessId)
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$ProcessId" -ErrorAction Stop
    if (-not $process) { throw 'A flow process ended before its token could be inspected.' }
    $owner = Invoke-CimMethod -InputObject $process -MethodName GetOwnerSid -ErrorAction Stop
    if ($owner.ReturnValue -ne 0 -or [string]::IsNullOrWhiteSpace([string]$owner.Sid)) {
        throw 'The token SID for a flow process could not be inspected.'
    }
    [string]$owner.Sid
}

function Get-EventDataMap {
    param([Parameter(Mandatory = $true)][System.Diagnostics.Eventing.Reader.EventRecord] $Event)
    $xml = [xml]$Event.ToXml()
    $data = @{}
    foreach ($item in $xml.Event.EventData.Data) { $data[[string]$item.Name] = [string]$item.'#text' }
    return $data
}

function Test-EventProcessId {
    param([string] $EventProcessId, [int] $ProcessId)
    $value = ([string]$EventProcessId).Trim()
    if ($value -match '^0[xX]([0-9a-fA-F]+)$') { return ([Convert]::ToInt32($Matches[1], 16) -eq $ProcessId) }
    if ($value -eq [string]$ProcessId -or $value -ieq $ProcessId.ToString('x')) { return $true }
    $parsed = 0
    if ([int]::TryParse($value, [Globalization.NumberStyles]::HexNumber, [Globalization.CultureInfo]::InvariantCulture, [ref]$parsed) -and $parsed -eq $ProcessId) { return $true }
    return $false
}

function Get-TargetFlowEvents {
    param([object[]] $Events, [string] $Address, [int[]] $ServerProcessIds)
    $matches = [System.Collections.Generic.List[object]]::new()
    foreach ($event in $Events) {
        $data = Get-EventDataMap -Event $event
        if ($data['DestPort'] -ne '53' -or $data['DestAddress'] -ne $Address) { continue }
        $isServer = $false
        foreach ($serverPid in $ServerProcessIds) {
            if (Test-EventProcessId -EventProcessId $data['ProcessID'] -ProcessId $serverPid) { $isServer = $true; break }
        }
        if (-not $isServer) {
            $matches.Add([pscustomobject]@{ Event = $event; Data = $data })
        }
    }
    @($matches)
}

function Get-FlowOwnerClassification {
    param(
        [Parameter(Mandatory = $true)][AllowNull()][string] $EventProcessId,
        [Parameter(Mandatory = $true)][int] $CallerProcessId,
        [Parameter(Mandatory = $true)][int] $DnsClientProcessId
    )
    if (Test-EventProcessId -EventProcessId $EventProcessId -ProcessId $CallerProcessId) { return 'caller_process' }
    if (Test-EventProcessId -EventProcessId $EventProcessId -ProcessId $DnsClientProcessId) { return 'dns_client_host_process' }
    if ([string]::IsNullOrWhiteSpace($EventProcessId) -or $EventProcessId -match '^(0[xX])?0+$' -or
        $EventProcessId -notmatch '^(0[xX])?[0-9a-fA-F]+$') { return 'pid_unavailable' }
    return 'other_process'
}

function Get-SafeFailureCategory {
    param([Parameter(Mandatory = $true)][Exception] $Exception)
    $inner = $Exception
    while ($inner.InnerException) { $inner = $inner.InnerException }
    switch ($inner.GetType().Name) {
        'UnauthorizedAccessException' { return 'access_denied' }
        'SecurityException' { return 'security_error' }
        'Win32Exception' { return "win32_$($inner.NativeErrorCode)" }
        'CimException' { return 'cim_error' }
        'ManagementException' { return 'management_error' }
        'SocketException' { return 'socket_error' }
        'TimeoutException' { return 'timeout' }
        'DirectoryNotFoundException' { return 'directory_missing' }
        'FileNotFoundException' { return 'file_missing' }
        'CommandNotFoundException' { return 'command_unavailable' }
        'ItemNotFoundException' { return 'item_missing' }
        'InvalidOperationException' { return 'invalid_operation' }
        'ArgumentException' { return 'invalid_argument' }
        'IOException' { return 'io_error' }
        default { return 'unexpected' }
    }
}

try {
    $phase = 'runner_guard'
    if ($env:GITHUB_ACTIONS -ne 'true' -or
        $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or
        [string]::IsNullOrWhiteSpace($env:RUNNER_TEMP)) {
        throw 'This experiment runs only on a disposable GitHub-hosted Windows runner.'
    }

    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = [Security.Principal.WindowsPrincipal]::new($identity)
    if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'The hosted runner must be an administrator to manage temporary accounts and audit policy.'
    }

    $phase = 'probe_path'
    $runnerTempPath = [IO.Path]::GetFullPath($env:RUNNER_TEMP)
    $runnerTempPrefix = $runnerTempPath.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
    $resolvedProbe = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $ProbePath -ErrorAction Stop).Path)
    if (-not $resolvedProbe.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or
        [IO.Path]::GetFileName($resolvedProbe) -ine 'WfpDnsFlowIdentityProbe.exe') {
        throw 'The probe executable must be inside RUNNER_TEMP.'
    }

    $phase = 'dns_snapshot_before'
    $dnsSnapshotBefore = Get-DnsAdapterSnapshot
    $dnsSnapshotCaptured = $true

    $phase = 'temp_directory'
    $runId = [Guid]::NewGuid().ToString('N')
    $tempRoot = [IO.Path]::GetFullPath((Join-Path $runnerTempPath "nextdns-wfp-flow-$runId"))
    if (-not $tempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase) -or (Test-Path -LiteralPath $tempRoot)) {
        throw 'Could not reserve a private temporary directory.'
    }
    New-Item -ItemType Directory -Path $tempRoot -ErrorAction Stop | Out-Null
    $tempRootCreated = $true

    $phase = 'create_accounts'
    $localUsersGroup = Get-LocalGroup | Where-Object { $_.SID.Value -eq 'S-1-5-32-545' } | Select-Object -First 1
    if (-not $localUsersGroup) { throw 'The standard local Users group was not found.' }
    $suffix = $runId.Substring(0, 10)
    $userNames = @("ndwfpa_$suffix", "ndwfpb_$suffix")
    $labels = @('A', 'B')
    $serverAddresses = @('127.0.0.2', '127.0.0.3')
    $sentinelIndexes = @(0, 1)
    $credentials = @{}

    foreach ($index in 0..1) {
        $passwordText = New-TemporaryPassword
        $securePassword = ConvertTo-SecureString -String $passwordText -AsPlainText -Force
        try {
            $user = New-LocalUser -Name $userNames[$index] -Password $securePassword -AccountNeverExpires `
                -PasswordNeverExpires -UserMayNotChangePassword -Description 'Ephemeral WFP flow identity probe'
            $createdUsers.Add($userNames[$index])
            $createdSids.Add($user.SID.Value)
            $members = @(Get-LocalGroupMember -Group $localUsersGroup.Name -ErrorAction Stop)
            if (@($members | Where-Object { $_.SID.Value -eq $user.SID.Value }).Count -eq 0) {
                Add-LocalGroupMember -Group $localUsersGroup.Name -Member $userNames[$index] -ErrorAction Stop
            }
            $credentials[$labels[$index]] = [PSCredential]::new("$env:COMPUTERNAME\$($userNames[$index])", $securePassword)
        }
        finally {
            $passwordText = $null
            if (-not $credentials.ContainsKey($labels[$index])) { $securePassword.Dispose() }
        }
    }
    $phase = 'validate_account_sids'
    if ($createdSids.Count -ne 2 -or $createdSids[0] -eq $createdSids[1] -or
        $createdSids -contains 'S-1-5-18' -or $createdSids -contains 'S-1-5-20') {
        throw 'The two temporary app-token SIDs were not distinct from each other and built-in service identities.'
    }

    $phase = 'dns_client_process'
    $dnsClientService = Get-CimInstance Win32_Service -Filter "Name='Dnscache'" -ErrorAction Stop
    if (-not $dnsClientService -or [int]$dnsClientService.ProcessId -le 0) {
        throw 'The DNS Client service did not expose a live process for flow correlation.'
    }
    $dnsClientProcessId = [int]$dnsClientService.ProcessId

    $phase = 'enable_process_privilege'
    $auditPrivilegeLease = [NextDnsWfpPrivilegeScope]::EnableSeSecurity()
    $phase = 'audit_policy_read'
    $auditSubcategory = [Guid]'0CCE9226-69AE-11D9-BED3-505054503030'
    $auditPolicyBefore = [NextDnsWfpAuditPolicy]::Query($auditSubcategory)
    $auditPolicyCaptured = $true
    $phase = 'audit_policy_enable'
    $enabledAuditPolicy = $auditPolicyBefore
    $enabledAuditPolicy.AuditingInformation = ($auditPolicyBefore.AuditingInformation -band 3) -bor 1
    [NextDnsWfpAuditPolicy]::Set($enabledAuditPolicy)
    $auditPolicyChanged = $true
    $auditPolicyActual = [NextDnsWfpAuditPolicy]::Query($auditSubcategory)
    if (($auditPolicyActual.AuditingInformation -band 1) -eq 0) {
        throw 'WFP connection success auditing could not be enabled for this experiment.'
    }

    $phase = 'start_dns_servers'
    $serverInfo = @()
    foreach ($index in 0..1) {
        $label = $labels[$index]
        $name = "wfp-$runId-$($label.ToLowerInvariant()).invalid"
        $serverReady = Join-Path $tempRoot "server-$label.ready"
        $serverStop = Join-Path $tempRoot "server-$label.stop"
        $server = [pscustomobject]@{
            Label = $label
            Address = $serverAddresses[$index]
            SentinelIndex = $sentinelIndexes[$index]
            Name = $name
            Ready = $serverReady
            Stop = $serverStop
        }
        $serverInfo += $server
        $process = Start-ProbeProcess -FilePath $resolvedProbe -Arguments @('--server', $server.Address, [string]$server.SentinelIndex, $server.Name, $server.Ready, $server.Stop)
        $serverProcesses.Add($process)
    }
    $phase = 'wait_dns_servers'
    foreach ($server in $serverInfo) {
        $null = Wait-ForMarker -Path $server.Ready -Process $serverProcesses[$server.Label -eq 'B' ? 1 : 0]
    }
    $serverProcessIds = @($serverProcesses | ForEach-Object { [int]$_.Id })

    $phase = 'start_query_processes'
    $captureStart = [DateTime]::UtcNow.AddSeconds(-1)
    foreach ($index in 0..1) {
        $label = $labels[$index]
        $server = $serverInfo[$index]
        foreach ($mode in @('--dns-api', '--direct-udp')) {
            $ready = Join-Path $tempRoot "$($label.ToLowerInvariant())-$($mode.Substring(2)).ready"
            $release = Join-Path $tempRoot "$($label.ToLowerInvariant())-$($mode.Substring(2)).release"
            $process = Start-ProbeProcess -FilePath $resolvedProbe -Arguments @($mode, $server.Address, $server.Name, [string]$server.SentinelIndex, $ready, $release) -Credential $credentials[$label]
            $queryProcesses.Add($process)
            $workerRecords.Add([pscustomobject]@{
                Label = $label
                Mode = $mode.Substring(2)
                Address = $server.Address
                ExpectedSid = $createdSids[$index]
                Name = $server.Name
                Ready = $ready
                Release = $release
                Process = $process
                ProcessId = [int]$process.Id
                OwnerSid = $null
            })
        }
    }

    $phase = 'wait_query_processes'
    foreach ($worker in $workerRecords) {
        $marker = Wait-ForMarker -Path $worker.Ready -Process $worker.Process
        $markerData = @{}
        foreach ($line in ($marker -split "`r?`n")) {
            if ($line -match '^([^=]+)=(.*)$') { $markerData[$Matches[1]] = $Matches[2] }
        }
        if (-not $markerData.ContainsKey('pid') -or [int]$markerData['pid'] -ne $worker.ProcessId -or
            -not $markerData.ContainsKey('sid') -or $markerData['sid'] -ne $worker.ExpectedSid) {
            throw 'A temporary DNS probe ran with an unexpected process or account identity.'
        }
        $phase = 'verify_query_tokens'
        $worker.OwnerSid = Get-ProcessOwnerSid -ProcessId $worker.ProcessId
        if ($worker.OwnerSid -ne $worker.ExpectedSid) { throw 'The probe process token SID did not match its temporary account.' }
    }

    $phase = 'read_5156_events'
    Start-Sleep -Milliseconds 800
    $eventXPath = "*[System[Provider[@Name='Microsoft-Windows-Security-Auditing'] and EventID=5156 and TimeCreated[@SystemTime >= '$($captureStart.ToString('o'))']] and EventData[Data[@Name='DestPort']='53' and (Data[@Name='DestAddress']='127.0.0.2' or Data[@Name='DestAddress']='127.0.0.3')]]"
    $auditEvents = @(Get-WinEvent -LogName Security -FilterXPath $eventXPath -ErrorAction SilentlyContinue)

    $phase = 'correlate_flow_processes'
    foreach ($worker in $workerRecords) {
        if ($worker.Mode -eq 'default-resolver') { continue }
        $targetEvents = @(Get-TargetFlowEvents -Events $auditEvents -Address $worker.Address -ServerProcessIds $serverProcessIds)
        if ($worker.Mode -eq 'direct-udp') {
            $controlEvents = @($targetEvents | Where-Object { Test-EventProcessId -EventProcessId $_.Data['ProcessID'] -ProcessId $worker.ProcessId })
            if ($controlEvents.Count -eq 0) {
                $failureStage = 'verify_direct_control'
                $failureCategory = 'wfp_event_not_found'
                throw 'The direct UDP control did not produce a matching WFP 5156 event.'
            }
            foreach ($event in $controlEvents) {
                $ownerSid = Get-ProcessOwnerSid -ProcessId $worker.ProcessId
                if ($ownerSid -ne $worker.ExpectedSid) { throw 'The direct UDP WFP process identity did not match the control account.' }
            }
            $probeResults.Add("control=$($worker.Label) flow_process_sid=caller direct_pid_match=true")
            continue
        }

        $directControlPids = @($workerRecords | Where-Object { $_.Label -eq $worker.Label -and $_.Mode -eq 'direct-udp' } | ForEach-Object { [int]$_.ProcessId })
        $targetEvents = @($targetEvents | Where-Object {
            $isDirectControl = $false
            foreach ($controlPid in $directControlPids) {
                if (Test-EventProcessId -EventProcessId $_.Data['ProcessID'] -ProcessId $controlPid) { $isDirectControl = $true; break }
            }
            -not $isDirectControl
        })

        if ($targetEvents.Count -eq 0) {
            $probeResults.Add("dns_api=$($worker.Label) flow=not_observed")
            $failureStage = 'observe_dns_api_flow'
            $failureCategory = 'wfp_event_not_found'
            Write-Host "DIAG stage=$failureStage category=$failureCategory"
            $failed = $true
            continue
        }

        $uniqueFlowIds = @($targetEvents | ForEach-Object { $_.Data['ProcessID'] } | Sort-Object -Unique)
        foreach ($flowId in $uniqueFlowIds) {
            $classification = Get-FlowOwnerClassification -EventProcessId $flowId -CallerProcessId $worker.ProcessId -DnsClientProcessId $dnsClientProcessId
            $probeResults.Add("dns_api=$($worker.Label) flow_owner=$classification")
        }
    }

    $phase = 'default_resolver_queries'
    $defaultResolverCaptureStart = [DateTime]::UtcNow.AddSeconds(-1)
    foreach ($index in 0..1) {
        $label = $labels[$index]
        $name = "wfp-default-$runId-$($label.ToLowerInvariant()).invalid"
        $ready = Join-Path $tempRoot "$($label.ToLowerInvariant())-default-resolver.ready"
        $release = Join-Path $tempRoot "$($label.ToLowerInvariant())-default-resolver.release"
        $windowStart = [DateTime]::UtcNow
        $process = Start-ProbeProcess -FilePath $resolvedProbe -Arguments @('--default-resolver', $name, $ready, $release) -Credential $credentials[$label]
        $queryProcesses.Add($process)
        $marker = Wait-ForMarker -Path $ready -Process $process
        $markerData = @{}
        foreach ($line in ($marker -split "`r?`n")) {
            if ($line -match '^([^=]+)=(.*)$') { $markerData[$Matches[1]] = $Matches[2] }
        }
        if (-not $markerData.ContainsKey('pid') -or [int]$markerData['pid'] -ne $process.Id -or
            -not $markerData.ContainsKey('sid') -or $markerData['sid'] -ne $createdSids[$index] -or
            -not $markerData.ContainsKey('session_id') -or
            -not $markerData.ContainsKey('resolver_result') -or
            $markerData['resolver_result'] -notin @('empty', 'resolved', 'resolver_error')) {
            throw 'A default-resolver call did not complete under its expected temporary account.'
        }
        $ownerSid = Get-ProcessOwnerSid -ProcessId ([int]$process.Id)
        if ($ownerSid -ne $createdSids[$index]) { throw 'The default-resolver process token did not match its temporary account.' }

        $workerRecords.Add([pscustomobject]@{
            Label = $label
            Mode = 'default-resolver'
            ExpectedSid = $createdSids[$index]
            Ready = $ready
            Release = $release
            Process = $process
            ProcessId = [int]$process.Id
            SessionId = [int]$markerData['session_id']
            ResolverResult = [string]$markerData['resolver_result']
            WindowStartUtc = $windowStart
            WindowEndUtc = [DateTime]::UtcNow
        })
        Start-Sleep -Milliseconds 1200
    }

    $phase = 'read_default_resolver_5156_events'
    $defaultEventXPath = "*[System[Provider[@Name='Microsoft-Windows-Security-Auditing'] and EventID=5156 and TimeCreated[@SystemTime >= '$($defaultResolverCaptureStart.ToString('o'))']] and EventData[Data[@Name='DestPort']='53']]"
    $defaultAuditEvents = @(Get-WinEvent -LogName Security -FilterXPath $defaultEventXPath -ErrorAction SilentlyContinue)
    foreach ($worker in @($workerRecords | Where-Object Mode -eq 'default-resolver')) {
        $windowStart = $worker.WindowStartUtc.AddMilliseconds(-250)
        $windowEnd = $worker.WindowEndUtc.AddMilliseconds(500)
        $matchingEvents = [System.Collections.Generic.List[object]]::new()
        foreach ($event in $defaultAuditEvents) {
            $eventTime = $event.TimeCreated.ToUniversalTime()
            if ($eventTime -lt $windowStart -or $eventTime -gt $windowEnd) { continue }
            $data = Get-EventDataMap -Event $event
            if ($data['DestPort'] -eq '53') { $matchingEvents.Add($data) }
        }
        if ($matchingEvents.Count -eq 0) {
            $probeResults.Add("default_resolver=$($worker.Label) session_id=$($worker.SessionId) call=completed result=$($worker.ResolverResult) window_event_owner=not_observed correlation=temporal_only")
            continue
        }
        $owners = @($matchingEvents | ForEach-Object {
            Get-FlowOwnerClassification -EventProcessId $_['ProcessID'] -CallerProcessId $worker.ProcessId -DnsClientProcessId $dnsClientProcessId
        } | Sort-Object -Unique)
        $probeResults.Add("default_resolver=$($worker.Label) session_id=$($worker.SessionId) call=completed result=$($worker.ResolverResult) window_event_owner=$($owners -join ',') correlation=temporal_only requester_identity=not_inferred")
    }
}
catch {
    $failed = $true
    if (-not $failureStage) { $failureStage = $phase }
    if (-not $failureCategory) { $failureCategory = Get-SafeFailureCategory -Exception $_.Exception }
    Write-Host "DIAG stage=$failureStage category=$failureCategory"
    Write-Host 'FAIL: the WFP DNS flow experiment could not complete; raw identities were omitted.'
}
finally {
    $phase = 'cleanup_query_processes'
    foreach ($worker in $workerRecords) {
        try { Set-Content -LiteralPath $worker.Release -Value 'release' -Encoding Ascii -ErrorAction SilentlyContinue }
        catch { }
    }

    foreach ($process in $queryProcesses) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) {
                if (-not $process.WaitForExit(5000)) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
            }
        }
        catch { $cleanupErrors.Add('A temporary query process could not be stopped.') }
        try { $process.Dispose() } catch { }
    }

    if ($tempRootCreated) {
        foreach ($server in @('A', 'B')) {
            $marker = Join-Path $tempRoot "server-$server.stop"
            try { Set-Content -LiteralPath $marker -Value 'stop' -Encoding Ascii -ErrorAction SilentlyContinue }
            catch { }
        }
    }
    foreach ($process in $serverProcesses) {
        try {
            $process.Refresh()
            if (-not $process.HasExited) {
                if (-not $process.WaitForExit(3000)) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue }
            }
        }
        catch { $cleanupErrors.Add('A temporary loopback DNS server could not be stopped.') }
        try { $process.Dispose() } catch { }
    }

    if ($auditPolicyCaptured -and $auditPolicyChanged) {
        $phase = 'restore_audit_policy'
        try {
            $restorePolicy = $auditPolicyBefore
            $sourceFlags = [uint]$auditPolicyBefore.AuditingInformation
            $restoreSetFlags = $sourceFlags
            if ($sourceFlags -eq 0) {
                # POLICY_AUDIT_EVENT_UNCHANGED (0) cannot clear the temporary success flag.
                $restoreSetFlags = 4 # POLICY_AUDIT_EVENT_NONE
                $restorePolicy.AuditingInformation = $restoreSetFlags
            }
            [NextDnsWfpAuditPolicy]::Set($restorePolicy)
            $auditPolicyAfter = [NextDnsWfpAuditPolicy]::Query([Guid]'0CCE9226-69AE-11D9-BED3-505054503030')
            $observedRestoreFlags = [uint]$auditPolicyAfter.AuditingInformation
            if ($observedRestoreFlags -ne $sourceFlags) {
                Write-Host "DIAG stage=restore_audit_policy category=policy_state_mismatch source=$sourceFlags set=$restoreSetFlags observed=$observedRestoreFlags"
                $cleanupErrors.Add('The previous WFP connection audit behavior could not be restored.')
            }
            else {
                $auditPolicyChanged = $false
            }
        }
        catch {
            $category = Get-SafeFailureCategory -Exception $_.Exception
            Write-Host "DIAG stage=restore_audit_policy category=$category"
            $cleanupErrors.Add('The previous WFP connection audit behavior could not be restored.')
        }
    }

    if ($auditPrivilegeLease) {
        try {
            $phase = 'restore_process_privilege'
            $auditPrivilegeLease.Dispose()
            $auditPrivilegeLease = $null
        }
        catch {
            $category = Get-SafeFailureCategory -Exception $_.Exception
            Write-Host "DIAG stage=restore_process_privilege category=$category"
            $cleanupErrors.Add('The original runner process privilege state could not be restored.')
        }
    }

    foreach ($credential in $credentials.Values) {
        try { $credential.Password.Dispose() } catch { }
    }
    $credentials.Clear()

    foreach ($sid in $createdSids) {
        try {
            $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'" -ErrorAction Stop
            if ($profile -and $profile.Loaded) { throw 'A temporary account profile was still loaded after process cleanup.' }
            if ($profile) { Remove-CimInstance -InputObject $profile -ErrorAction Stop }
        }
        catch { $cleanupErrors.Add('A temporary Windows profile could not be removed.') }
    }
    foreach ($userName in $createdUsers) {
        try { Remove-LocalUser -Name $userName -ErrorAction Stop }
        catch { $cleanupErrors.Add('A temporary local account could not be removed.') }
    }

    if ($dnsSnapshotCaptured) {
        $phase = 'dns_snapshot_after'
        try {
            $dnsSnapshotAfter = Get-DnsAdapterSnapshot
            if ($dnsSnapshotAfter -cne $dnsSnapshotBefore) {
                $failed = $true
                Write-Host 'FAIL: adapter DNS server addresses changed during the experiment.'
            }
            else { Write-Host 'PASS: adapter DNS server addresses stayed unchanged.' }
        }
        catch {
            $failed = $true
            $cleanupErrors.Add('Adapter DNS settings could not be verified after the experiment.')
        }
    }

    if ($tempRootCreated -and (Test-Path -LiteralPath $tempRoot)) {
        try {
            $resolvedTempRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $tempRoot).Path)
            if (-not $resolvedTempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'The temporary directory resolved outside RUNNER_TEMP.'
            }
            Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force -ErrorAction Stop
        }
        catch { $cleanupErrors.Add('The isolated temporary directory could not be removed.') }
    }

    $summary = @(
        '## WFP DNS flow identity experiment'
        ''
        '- Uses two temporary accounts, two fake UDP DNS servers bound only to 127.0.0.2/127.0.0.3, and unique `.invalid` names.'
        '- Compares a `DnsQueryEx` call with an explicit loopback server to a direct UDP control under each account.'
        '- Temporarily enables SeSecurityPrivilege on the runner process token, reads WFP event 5156 (PID/application), then restores the prior token and audit behavior.'
        '- Does not change adapter DNS, NRPT, HOSTS, firewall rules, or the default resolver; checks adapter DNS addresses before and after.'
        '- Also makes one `Dns.GetHostAddresses` call per temporary account for a unique random `.invalid` name through the runner-configured default resolver; this can send those test names to the runner DNS endpoint.'
        '- The default-resolver query does not change adapter DNS, NRPT, HOSTS, firewall rules, or services. It checks the adapter DNS address snapshot before and after.'
        '- Event 5156 identifies a flow process PID, not the original DNS requester. Unknown PIDs are labeled `other_process`; their SID and image are not queried, and the requester identity is never inferred from a Dnscache-host process.'
        '- Two process accounts are not two WTS sessions. This experiment measures default-resolver flow ownership; it does not establish user or session isolation.'
        ''
        'Observed classifications:'
        ($probeResults | ForEach-Object { "- $_" })
    ) -join [Environment]::NewLine
    if (-not [string]::IsNullOrWhiteSpace($env:GITHUB_STEP_SUMMARY)) {
        try { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value $summary -Encoding utf8 }
        catch { $cleanupErrors.Add('The scope summary could not be written.') }
    }
}

if ($cleanupErrors.Count -gt 0) { $failed = $true }
if ($cleanupErrors.Count -gt 0) { Write-Host "DIAG stage=cleanup category=cleanup_incomplete count=$($cleanupErrors.Count)" }
if ($failed) { exit 1 }
foreach ($result in $probeResults) {
    if ($result -match '^control=([AB]) flow_process_sid=caller direct_pid_match=true$') {
        Write-Host "RESULT control=$($Matches[1]) flow_process_sid=caller direct_pid_match=true"
    }
    elseif ($result -match '^dns_api=([AB]) flow_owner=(caller_process|dns_client_host_process|other_process|pid_unavailable)$') {
        Write-Host "RESULT dns_api=$($Matches[1]) flow_owner=$($Matches[2]) requester_identity=not_inferred"
    }
    elseif ($result -match '^default_resolver=([AB]) session_id=(\d+) call=completed result=(empty|resolved|resolver_error) window_event_owner=([a-z_,]+) correlation=temporal_only( requester_identity=not_inferred)?$') {
        Write-Host "RESULT default_resolver=$($Matches[1]) session_id=$($Matches[2]) call=completed result=$($Matches[3]) window_event_owner=$($Matches[4]) correlation=temporal_only requester_identity=not_inferred"
    }
}
Write-Host 'PASS: WFP 5156 flow observations and default-resolver calls completed; no DNS adapter setting changed.'
Write-Host 'LIMIT: 5156 flow ownership does not identify the original requester; two process accounts are not two WTS sessions.'
if (@($probeResults | Where-Object { $_ -match '^default_resolver=.*window_event_owner=not_observed' }).Count -gt 0) {
    Write-Warning 'WFP-DEFAULT-RESOLVER-INCONCLUSIVE: no matching port-53 event was visible in at least one query window; the API call did complete.'
}
