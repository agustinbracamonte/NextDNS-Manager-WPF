$ErrorActionPreference = 'Stop'

if ($env:GITHUB_ACTIONS -ne 'true' -or $env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or -not $env:RUNNER_TEMP) {
    throw 'Este experimento solo se ejecuta en un runner Windows hospedado por GitHub.'
}

$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = [Security.Principal.WindowsPrincipal]::new($identity)
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'El runner no tiene permisos administrativos para crear cuentas y sesiones temporales.'
}

$nativeSource = @'
using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Text;

public static class NextDnsInteractiveSessionExperimentNative
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WtsSessionInfo
    {
        public int SessionId;
        public IntPtr WinStationName;
        public int State;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct Credential
    {
        public uint Flags;
        public uint Type;
        public IntPtr TargetName;
        public IntPtr Comment;
        public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
        public uint CredentialBlobSize;
        public IntPtr CredentialBlob;
        public uint Persist;
        public uint AttributeCount;
        public IntPtr Attributes;
        public IntPtr TargetAlias;
        public IntPtr UserName;
    }

    public sealed class Session
    {
        public int SessionId { get; set; }
        public int State { get; set; }
        public string UserName { get; set; }
        public string Domain { get; set; }
    }

    [DllImport("wtsapi32.dll", EntryPoint = "WTSEnumerateSessionsW", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSEnumerateSessions(IntPtr server, int reserved, int version, out IntPtr sessions, out int count);

    [DllImport("wtsapi32.dll", EntryPoint = "WTSQuerySessionInformationW", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSQuerySessionInformation(IntPtr server, int sessionId, int infoClass, out IntPtr buffer, out int bytesReturned);

    [DllImport("wtsapi32.dll")]
    private static extern void WTSFreeMemory(IntPtr memory);

    [DllImport("wtsapi32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSLogoffSession(IntPtr server, int sessionId, [MarshalAs(UnmanagedType.Bool)] bool wait);

    [DllImport("advapi32.dll", EntryPoint = "CredWriteW", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredWrite(ref Credential credential, uint flags);

    [DllImport("advapi32.dll", EntryPoint = "CredDeleteW", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredDelete(string targetName, uint type, uint flags);

    [DllImport("advapi32.dll", EntryPoint = "CredReadW", SetLastError = true, CharSet = CharSet.Unicode)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CredRead(string targetName, uint type, uint flags, out IntPtr credential);

    [DllImport("advapi32.dll")]
    private static extern void CredFree(IntPtr buffer);

    private static string QueryString(int sessionId, int infoClass)
    {
        IntPtr buffer = IntPtr.Zero;
        int bytesReturned;
        if (!WTSQuerySessionInformation(IntPtr.Zero, sessionId, infoClass, out buffer, out bytesReturned))
            return String.Empty;
        try { return buffer == IntPtr.Zero ? String.Empty : Marshal.PtrToStringUni(buffer) ?? String.Empty; }
        finally { if (buffer != IntPtr.Zero) WTSFreeMemory(buffer); }
    }

    public static Session[] GetSessions()
    {
        IntPtr buffer = IntPtr.Zero;
        int count;
        if (!WTSEnumerateSessions(IntPtr.Zero, 0, 1, out buffer, out count))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "No se pudieron enumerar las sesiones WTS.");
        try
        {
            int size = Marshal.SizeOf(typeof(WtsSessionInfo));
            var result = new Session[count];
            for (int i = 0; i < count; i++)
            {
                var item = (WtsSessionInfo)Marshal.PtrToStructure(IntPtr.Add(buffer, i * size), typeof(WtsSessionInfo));
                result[i] = new Session {
                    SessionId = item.SessionId,
                    State = item.State,
                    UserName = QueryString(item.SessionId, 5),
                    Domain = QueryString(item.SessionId, 7)
                };
            }
            return result;
        }
        finally { if (buffer != IntPtr.Zero) WTSFreeMemory(buffer); }
    }

    public static void Logoff(int sessionId)
    {
        if (!WTSLogoffSession(IntPtr.Zero, sessionId, true))
            throw new Win32Exception(Marshal.GetLastWin32Error(), "No se pudo cerrar una sesión temporal.");
    }

    public static void WriteRdpCredential(string targetName, string userName, string password)
    {
        byte[] secret = Encoding.Unicode.GetBytes(password);
        IntPtr target = IntPtr.Zero, user = IntPtr.Zero, blob = IntPtr.Zero;
        try
        {
            target = Marshal.StringToCoTaskMemUni(targetName);
            user = Marshal.StringToCoTaskMemUni(userName);
            blob = Marshal.AllocHGlobal(secret.Length);
            Marshal.Copy(secret, 0, blob, secret.Length);
            var credential = new Credential {
                Type = 2, // CRED_TYPE_DOMAIN_PASSWORD, consumed by Microsoft authentication packages.
                TargetName = target,
                UserName = user,
                CredentialBlob = blob,
                CredentialBlobSize = (uint)secret.Length,
                Persist = 1 // CRED_PERSIST_SESSION; removed again in cleanup.
            };
            if (!CredWrite(ref credential, 0))
                throw new Win32Exception(Marshal.GetLastWin32Error(), "No se pudo guardar una credencial temporal de sesión.");
        }
        finally
        {
            Array.Clear(secret, 0, secret.Length);
            if (blob != IntPtr.Zero) { for (int i = 0; i < secret.Length; i++) Marshal.WriteByte(blob, i, 0); Marshal.FreeHGlobal(blob); }
            if (target != IntPtr.Zero) Marshal.FreeCoTaskMem(target);
            if (user != IntPtr.Zero) Marshal.FreeCoTaskMem(user);
        }
    }

    public static void DeleteRdpCredential(string targetName)
    {
        if (!CredDelete(targetName, 2, 0))
        {
            int error = Marshal.GetLastWin32Error();
            if (error != 1168) throw new Win32Exception(error, "No se pudo borrar una credencial temporal de sesión.");
        }
    }

    public static bool HasRdpCredential(string targetName)
    {
        foreach (uint type in new uint[] { 2, 1 })
        {
            IntPtr credential;
            if (CredRead(targetName, type, 0, out credential))
            {
                CredFree(credential);
                return true;
            }
            int error = Marshal.GetLastWin32Error();
            if (error != 1168) throw new Win32Exception(error, "No se pudo comprobar el destino de credencial temporal.");
        }
        return false;
    }
}
'@
Add-Type -TypeDefinition $nativeSource -Language CSharp

function New-TemporaryPassword {
    $bytes = [byte[]]::new(32)
    [Security.Cryptography.RandomNumberGenerator]::Fill($bytes)
    try { return ('Aa9!' + [Convert]::ToBase64String($bytes)) }
    finally { [Array]::Clear($bytes, 0, $bytes.Length) }
}

function Get-ActiveSessionsForUser([string] $userName) {
    @([NextDnsInteractiveSessionExperimentNative]::GetSessions() | Where-Object {
        $_.State -eq 0 -and $_.UserName -ieq $userName
    })
}

function Get-RdpStateLabel([int] $state) {
    switch ($state) {
        0 { 'active' }
        1 { 'connected' }
        2 { 'connect_query' }
        3 { 'shadow' }
        4 { 'disconnected' }
        5 { 'idle' }
        6 { 'listen' }
        7 { 'reset' }
        8 { 'down' }
        9 { 'init' }
        default { 'unknown' }
    }
}

function Test-LoopbackTcpPort([string] $address, [int] $port) {
    $client = $null
    $status = 'error'
    try {
        $parsedAddress = [Net.IPAddress]::Parse($address)
        $client = [Net.Sockets.TcpClient]::new($parsedAddress.AddressFamily)
        $connect = $client.ConnectAsync($parsedAddress, $port)
        if ($connect.Wait(1500)) {
            $null = $connect.GetAwaiter().GetResult()
            $status = 'connected'
        }
        else { $status = 'timeout' }
    }
    catch [Net.Sockets.SocketException] {
        $status = switch ($_.Exception.SocketErrorCode) {
            ([Net.Sockets.SocketError]::ConnectionRefused) { 'refused' }
            ([Net.Sockets.SocketError]::TimedOut) { 'timeout' }
            ([Net.Sockets.SocketError]::AccessDenied) { 'denied' }
            default { 'socket_error' }
        }
    }
    catch [AggregateException] {
        $baseException = $_.Exception.GetBaseException()
        if ($baseException -is [Net.Sockets.SocketException]) {
            $status = switch ($baseException.SocketErrorCode) {
                ([Net.Sockets.SocketError]::ConnectionRefused) { 'refused' }
                ([Net.Sockets.SocketError]::TimedOut) { 'timeout' }
                ([Net.Sockets.SocketError]::AccessDenied) { 'denied' }
                default { 'socket_error' }
            }
        }
    }
    catch { $status = 'error' }
    finally { if ($client) { $null = $client.Dispose() } }
    return [string]$status
}

function Get-SafeEventIdSummary([string] $logName, [datetime] $startTime) {
    try {
        $channel = Get-WinEvent -ListLog $logName -ErrorAction Stop
        if (-not $channel.IsEnabled) { return 'disabled' }
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = $logName; StartTime = $startTime } -MaxEvents 40 -ErrorAction SilentlyContinue)
        if ($events.Count -eq 0) { return 'none' }
        $counts = @($events | Group-Object Id | Sort-Object { [int]$_.Name } | ForEach-Object { '{0}x{1}' -f $_.Name, $_.Count })
        return $counts -join ','
    }
    catch { return 'unavailable' }
}

function Get-SafeRdpLogonFailureSummary([string[]] $probeUserNames, [datetime] $startTime) {
    try {
        $events = @(Get-WinEvent -FilterHashtable @{ LogName = 'Security'; Id = 4625; StartTime = $startTime } -MaxEvents 100 -ErrorAction SilentlyContinue)
    }
    catch { return 'unavailable' }

    $failures = @{}
    foreach ($event in $events) {
        try {
            [xml]$xml = $event.ToXml()
            $data = @{}
            foreach ($item in @($xml.Event.EventData.Data)) {
                $fieldName = [string]$item.GetAttribute('Name')
                if ($fieldName) { $data[$fieldName] = [string]$item.InnerText }
            }
            if ($data['LogonType'] -ne '10' -or $probeUserNames -notcontains $data['TargetUserName']) { continue }

            $status = [string]$data['Status']
            $subStatus = [string]$data['SubStatus']
            if ($status -notmatch '^0x[0-9a-fA-F]{8}$') { $status = 'unknown' }
            if ($subStatus -notmatch '^0x[0-9a-fA-F]{8}$') { $subStatus = 'unknown' }
            $key = '{0}/{1}' -f $status.ToLowerInvariant(), $subStatus.ToLowerInvariant()
            if (-not $failures.ContainsKey($key)) { $failures[$key] = 0 }
            $failures[$key]++
        }
        catch { }
    }

    if ($failures.Count -eq 0) { return 'none' }
    return (@($failures.Keys | Sort-Object | ForEach-Object { '{0}x{1}' -f $_, $failures[$_] }) -join ',')
}

function Write-SafeRdpFailureDiagnostics(
    [string[]] $probeUserNames,
    [int] $runnerSessionId,
    [int] $port,
    [string[]] $loopbackAddresses,
    [System.Diagnostics.Process[]] $clientProcesses,
    [int[]] $baselineMstscProcessIds,
    [datetime] $probeStartedAt
) {
    try {
        $sessions = @([NextDnsInteractiveSessionExperimentNative]::GetSessions())
        $rows = foreach ($session in $sessions) {
            $state = Get-RdpStateLabel ([int]$session.State)
            if ($session.State -eq 6) { $role = 'listener' }
            elseif ([string]$session.UserName -ieq $probeUserNames[0]) { $role = 'probe_a' }
            elseif ([string]$session.UserName -ieq $probeUserNames[1]) { $role = 'probe_b' }
            elseif ([int]$session.SessionId -eq $runnerSessionId) { $role = 'runner_process' }
            else { $role = 'other' }
            [pscustomobject]@{ Role = $role; State = $state }
        }

        $roleSummaries = foreach ($role in @('probe_a', 'probe_b', 'runner_process', 'other', 'listener')) {
            $states = @($rows | Where-Object Role -eq $role | Group-Object State | Sort-Object Name | ForEach-Object {
                if ($_.Count -gt 1) { '{0}x{1}' -f $_.Name, $_.Count } else { $_.Name }
            })
            '{0}={1}' -f $role, $(if ($states.Count -gt 0) { $states -join '+' } else { 'none' })
        }
        Write-Host ('DIAG wts {0}' -f ($roleSummaries -join ' '))
    }
    catch { Write-Host 'DIAG wts=unavailable' }

    try {
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
        $listenerCounts = @{ wildcard = 0; loopback = 0; specific = 0 }
        foreach ($listener in $listeners) {
            try {
                $address = [Net.IPAddress]::Parse([string]$listener.LocalAddress)
                if ($address.Equals([Net.IPAddress]::Any) -or $address.Equals([Net.IPAddress]::IPv6Any)) { $listenerCounts.wildcard++ }
                elseif ($address.IsLoopback) { $listenerCounts.loopback++ }
                else { $listenerCounts.specific++ }
            }
            catch { $listenerCounts.specific++ }
        }
        Write-Host ('DIAG rdp_listener count={0} wildcard={1} loopback={2} specific={3}' -f $listeners.Count, $listenerCounts.wildcard, $listenerCounts.loopback, $listenerCounts.specific)
    }
    catch { Write-Host 'DIAG rdp_listener=unavailable' }

    $loopbackResults = foreach ($address in $loopbackAddresses) {
        $label = if ([string]$address -eq '127.0.0.1') { 'primary' } else { 'secondary' }
        $result = Test-LoopbackTcpPort -address $address -port $port
        $resultParts = @($result | ForEach-Object { [string]$_ })
        $resultText = if ($resultParts.Count -eq 0) { 'no_result' } else { $resultParts -join ',' }
        '{0}={1}' -f $label, $resultText
    }
    Write-Host ('DIAG rdp_loopback_tcp {0}' -f ($loopbackResults -join ' '))

    try {
        $trackedClientIds = @($clientProcesses | Where-Object {
            try { $_.Refresh(); -not $_.HasExited } catch { $false }
        } | ForEach-Object { [int]$_.Id })
        $newMstscIds = @(
            Get-Process -Name 'mstsc' -ErrorAction SilentlyContinue | Where-Object {
                $baselineMstscProcessIds -notcontains [int]$_.Id
            } | ForEach-Object { [int]$_.Id }
        )
        $clientIds = @(($trackedClientIds + $newMstscIds) | Sort-Object -Unique)
        $clientConnections = @(
            Get-NetTCPConnection -RemotePort $port -ErrorAction SilentlyContinue | Where-Object {
                $clientIds -contains [int]$_.OwningProcess -and $loopbackAddresses -contains [string]$_.RemoteAddress
            }
        )
        $connectionStates = @($clientConnections | Group-Object State | Sort-Object Name | ForEach-Object { '{0}x{1}' -f $_.Name, $_.Count })
        Write-Host ('DIAG rdp_client_tcp states={0}' -f $(if ($connectionStates.Count -gt 0) { $connectionStates -join ',' } else { 'none' }))
    }
    catch { Write-Host 'DIAG rdp_client_tcp=unavailable' }

    $remoteEvents = Get-SafeEventIdSummary -logName 'Microsoft-Windows-TerminalServices-RemoteConnectionManager/Operational' -startTime $probeStartedAt
    $sessionEvents = Get-SafeEventIdSummary -logName 'Microsoft-Windows-TerminalServices-LocalSessionManager/Operational' -startTime $probeStartedAt
    $logonFailures = Get-SafeRdpLogonFailureSummary -probeUserNames $probeUserNames -startTime $probeStartedAt
    Write-Host ("DIAG rdp_events remote_connection_manager={0} local_session_manager={1} probe_logon_failures={2}" -f $remoteEvents, $sessionEvents, $logonFailures)
}

function Wait-ForActiveSession([string] $userName, [int] $timeoutSeconds, [datetime] $probeStartedAt) {
    $deadline = [DateTime]::UtcNow.AddSeconds($timeoutSeconds)
    do {
        $sessions = Get-ActiveSessionsForUser $userName
        if ($sessions.Count -eq 1) { return $sessions[0] }
        if ($sessions.Count -gt 1) { throw 'Una cuenta temporal abrió más de una sesión RDP.' }
        Start-Sleep -Seconds 1
    } while ([DateTime]::UtcNow -lt $deadline)
    Write-SafeRdpFailureDiagnostics -probeUserNames $accountNames -runnerSessionId ([System.Diagnostics.Process]::GetCurrentProcess().SessionId) `
        -port $rdpPort -loopbackAddresses $addresses -clientProcesses @($clientProcesses) `
        -baselineMstscProcessIds $baselineMstscProcessIds -probeStartedAt $probeStartedAt
    foreach ($client in $clientProcesses) {
        $client.Refresh()
        if ($client.HasExited) { Write-Host ("Cliente RDP terminó; código={0}." -f $client.ExitCode) }
        else { Write-Host 'Cliente RDP sigue abierto sin sesión confirmada.' }
    }
    throw 'No apareció una sesión RDP activa para una de las cuentas temporales.'
}

$runId = [Guid]::NewGuid().ToString('N')
$runnerTempPath = [IO.Path]::GetFullPath($env:RUNNER_TEMP)
$runnerTempPrefix = $runnerTempPath.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
$tempRoot = [IO.Path]::GetFullPath((Join-Path $runnerTempPath "nextdns-two-sessions-$runId"))
if (-not $tempRoot.StartsWith($runnerTempPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw 'La carpeta temporal quedó fuera de RUNNER_TEMP; se cancela antes de modificar el runner.'
}
$rdpPort = 3389
$rdpRegistry = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
$listenerRegistry = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp'
$firewallRuleName = "NextDNS-Session-Probe-$runId"
$accountNames = @("ndm1_$($runId.Substring(0, 10))", "ndm2_$($runId.Substring(0, 10))")
$targets = @('TERMSRV/127.0.0.1', 'TERMSRV/127.0.0.2')
$addresses = @('127.0.0.1', '127.0.0.2')
$createdUsers = [System.Collections.Generic.List[string]]::new()
$createdUserSids = [System.Collections.Generic.List[string]]::new()
$credentialTargets = [System.Collections.Generic.List[string]]::new()
$clientProcesses = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
$disabledFirewallRules = [System.Collections.Generic.List[string]]::new()
$cleanupErrors = [System.Collections.Generic.List[string]]::new()
$originalRegistryValue = $null
$registryValueExisted = $false
$rdpRegistryStateCaptured = $false
$originalServiceMode = $null
$originalServiceRunning = $false
$serviceStateCaptured = $false
$firewallRuleCreated = $false
$tempDirectoryCreated = $false
$primaryError = $null

try {
    $os = Get-CimInstance Win32_OperatingSystem
    if ($os.ProductType -ne 3) { throw 'El runner esperado es Windows Server; se cancela antes de habilitar RDP.' }
    $profiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore | Where-Object Enabled)
    if ($profiles.Count -eq 0 -or @($profiles | Where-Object DefaultInboundAction -ne 'Block').Count -gt 0) {
        throw 'El firewall no aplica bloqueo entrante por defecto; se cancela para no exponer RDP.'
    }

    $listener = Get-ItemProperty -LiteralPath $listenerRegistry -Name PortNumber -ErrorAction Stop
    $rdpPort = [int]$listener.PortNumber
    if ($rdpPort -ne 3389) { throw 'El listener no usa el puerto predeterminado requerido por las credenciales temporales.' }

    $rdpGroup = Get-LocalGroup | Where-Object { $_.SID.Value -eq 'S-1-5-32-555' }
    if (-not $rdpGroup) { throw 'No se encontró el grupo local de usuarios de Escritorio remoto.' }
    foreach ($target in $targets) {
        if ([NextDnsInteractiveSessionExperimentNative]::HasRdpCredential($target)) {
            throw 'El runner ya tiene una credencial RDP para un destino temporal; se cancela sin sobrescribirla.'
        }
    }

    # Close any existing broad TCP/UDP 3389 allow rules while this listener is used.
    $allAllowRules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Action Allow -Enabled True)
    foreach ($rule in $allAllowRules) {
        $isRdpPortRule = $false
        foreach ($filter in @(Get-NetFirewallPortFilter -AssociatedNetFirewallRule $rule -ErrorAction SilentlyContinue)) {
            $protocol = [string]$filter.Protocol
            $ports = @($filter.LocalPort | ForEach-Object { [string]$_ })
            if ($protocol -in @('TCP', 'UDP', '6', '17', 'Any', '256') -and ($ports -contains [string]$rdpPort -or $ports -contains 'Any')) {
                $isRdpPortRule = $true
                break
            }
        }
        if ($isRdpPortRule) {
            if ($rule.PolicyStoreSourceType -ne 'Local') {
                throw 'Hay una regla RDP activa administrada por política que no se puede restringir con seguridad.'
            }
            Set-NetFirewallRule -Name $rule.Name -Enabled False -ErrorAction Stop
            $disabledFirewallRules.Add($rule.Name)
        }
    }

    New-NetFirewallRule -Name $firewallRuleName -DisplayName 'NextDNS temporary loopback RDP session probe' `
        -Direction Inbound -Action Allow -Enabled True -Protocol TCP -LocalPort $rdpPort `
        -LocalAddress '127.0.0.0/8' -RemoteAddress '127.0.0.0/8' -Profile Any | Out-Null
    $firewallRuleCreated = $true

    $service = Get-Service -Name TermService -ErrorAction Stop
    $serviceInfo = Get-CimInstance Win32_Service -Filter "Name='TermService'" -ErrorAction Stop
    $originalServiceMode = $serviceInfo.StartMode
    $originalServiceRunning = $service.Status -eq 'Running'
    $serviceStateCaptured = $true

    $registryItem = Get-Item -LiteralPath $rdpRegistry -ErrorAction Stop
    $registryValueExisted = $registryItem.GetValueNames() -contains 'fDenyTSConnections'
    if ($registryValueExisted) { $originalRegistryValue = Get-ItemPropertyValue -LiteralPath $rdpRegistry -Name fDenyTSConnections }
    $rdpRegistryStateCaptured = $true
    if ($registryValueExisted) {
        Set-ItemProperty -LiteralPath $rdpRegistry -Name fDenyTSConnections -Value 0
    }
    else {
        New-ItemProperty -LiteralPath $rdpRegistry -Name fDenyTSConnections -PropertyType DWord -Value 0 | Out-Null
    }

    foreach ($index in 0..1) {
        $userName = $accountNames[$index]
        $passwordText = New-TemporaryPassword
        $securePassword = ConvertTo-SecureString -String $passwordText -AsPlainText -Force
        try {
            $user = New-LocalUser -Name $userName -Password $securePassword -AccountNeverExpires `
                -PasswordNeverExpires -UserMayNotChangePassword -Description 'Ephemeral RDP session isolation probe'
            $createdUsers.Add($userName)
            $createdUserSids.Add($user.SID.Value)
            Add-LocalGroupMember -Group $rdpGroup.Name -Member $userName -ErrorAction Stop
            [NextDnsInteractiveSessionExperimentNative]::WriteRdpCredential($targets[$index], "$env:COMPUTERNAME\$userName", $passwordText)
            $credentialTargets.Add($targets[$index])
        }
        finally {
            $passwordText = $null
            if ($securePassword) { $securePassword.Dispose() }
        }
    }

    if ($service.Status -ne 'Running') {
        if ($serviceInfo.StartMode -eq 'Disabled') { Set-Service -Name TermService -StartupType Manual }
        Start-Service -Name TermService -ErrorAction Stop
        (Get-Service TermService).WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds(20))
    }

    $listenerReady = $false
    for ($attempt = 0; $attempt -lt 20; $attempt++) {
        if (Get-NetTCPConnection -State Listen -LocalPort $rdpPort -ErrorAction SilentlyContinue) { $listenerReady = $true; break }
        Start-Sleep -Seconds 1
    }
    if (-not $listenerReady) { throw 'TermService no abrió el listener RDP local.' }

    if (Test-Path -LiteralPath $tempRoot) { throw 'La carpeta temporal aleatoria ya existe; se cancela sin modificarla.' }
    New-Item -ItemType Directory -Path $tempRoot -ErrorAction Stop | Out-Null
    $tempDirectoryCreated = $true
    $resolvedRunnerTemp = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $runnerTempPath).Path)
    $resolvedRunnerPrefix = $resolvedRunnerTemp.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
    $resolvedTempRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $tempRoot).Path)
    if (-not $resolvedTempRoot.StartsWith($resolvedRunnerPrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'La carpeta temporal resuelta salió de RUNNER_TEMP; se cancela.'
    }
    $probeStartedAt = Get-Date
    $baselineMstscProcessIds = @(
        Get-Process -Name 'mstsc' -ErrorAction SilentlyContinue | ForEach-Object { [int]$_.Id }
    )
    foreach ($index in 0..1) {
        $rdpFile = Join-Path $tempRoot "session-$index.rdp"
        @(
            "full address:s:$($addresses[$index])"
            "username:s:$env:COMPUTERNAME\$($accountNames[$index])"
            'prompt for credentials:i:0'
            'authentication level:i:0'
            'enablecredsspsupport:i:1'
            'redirectclipboard:i:0'
            'redirectdrives:s:'
        ) | Set-Content -LiteralPath $rdpFile -Encoding Ascii

        $client = Start-Process -FilePath (Join-Path $env:WINDIR 'System32\mstsc.exe') `
            -ArgumentList $rdpFile -WindowStyle Hidden -PassThru
        $clientProcesses.Add($client)
        $session = Wait-ForActiveSession -userName $accountNames[$index] -timeoutSeconds 45 -probeStartedAt $probeStartedAt
        if ($session.SessionId -le 0) { throw 'RDP no creó una sesión interactiva separada.' }
    }

    $active = @($accountNames | ForEach-Object { Get-ActiveSessionsForUser $_ })
    $activeSessionIds = @($active | Select-Object -ExpandProperty SessionId -Unique)
    if ($active.Count -ne 2 -or $activeSessionIds.Count -ne 2) {
        throw 'No coexistieron dos sesiones interactivas distintas.'
    }
    Write-Output 'PASS: dos cuentas temporales obtuvieron sesiones RDP interactivas simultáneas en el runner efímero. No se configuró DNS.'
}
catch {
    $primaryError = $_
}
finally {
    try {
        foreach ($session in [NextDnsInteractiveSessionExperimentNative]::GetSessions()) {
            if ($session.UserName -and ($accountNames -icontains $session.UserName)) {
                [NextDnsInteractiveSessionExperimentNative]::Logoff($session.SessionId)
            }
        }
    }
    catch { $cleanupErrors.Add('No se pudo cerrar alguna sesión de prueba.') }

    foreach ($process in $clientProcesses) {
        try { if (-not $process.HasExited) { Stop-Process -Id $process.Id -Force -ErrorAction SilentlyContinue } }
        catch { $cleanupErrors.Add('No se pudo cerrar un cliente RDP temporal.') }
    }

    foreach ($target in $credentialTargets) {
        try { [NextDnsInteractiveSessionExperimentNative]::DeleteRdpCredential($target) }
        catch { $cleanupErrors.Add('No se pudo borrar una credencial de sesión temporal.') }
    }

    if ($rdpRegistryStateCaptured) {
        if ($registryValueExisted) {
            try { Set-ItemProperty -LiteralPath $rdpRegistry -Name fDenyTSConnections -Value $originalRegistryValue -ErrorAction Stop }
            catch { $cleanupErrors.Add('No se pudo restaurar fDenyTSConnections.') }
        }
        else {
            try { Remove-ItemProperty -LiteralPath $rdpRegistry -Name fDenyTSConnections -ErrorAction Stop }
            catch { $cleanupErrors.Add('No se pudo restaurar el valor original de Terminal Services.') }
        }
    }

    if ($serviceStateCaptured) {
        try {
            $currentService = Get-Service -Name TermService -ErrorAction Stop
            if (-not $originalServiceRunning -and $currentService.Status -ne 'Stopped') {
                Stop-Service -Name TermService -Force -ErrorAction Stop
                (Get-Service TermService).WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(20))
            }
            $startupType = switch ($originalServiceMode) { 'Auto' { 'Automatic' } 'Disabled' { 'Disabled' } default { 'Manual' } }
            Set-Service -Name TermService -StartupType $startupType -ErrorAction Stop
        }
        catch { $cleanupErrors.Add('No se pudo restaurar el estado de TermService.') }
    }

    if ($firewallRuleCreated) {
        try { Remove-NetFirewallRule -Name $firewallRuleName -ErrorAction Stop }
        catch { $cleanupErrors.Add('No se pudo quitar la regla de firewall temporal.') }
    }
    foreach ($ruleName in $disabledFirewallRules) {
        try { Set-NetFirewallRule -Name $ruleName -Enabled True -ErrorAction Stop }
        catch { $cleanupErrors.Add('No se pudo restaurar una regla previa de firewall.') }
    }

    foreach ($sid in $createdUserSids) {
        try {
            $profile = Get-CimInstance Win32_UserProfile -Filter "SID='$sid'" -ErrorAction Stop
            if ($profile -and $profile.Loaded) { throw 'El perfil temporal sigue cargado después del logoff.' }
            if ($profile) { Remove-CimInstance -InputObject $profile -ErrorAction Stop }
        }
        catch { $cleanupErrors.Add('No se pudo eliminar un perfil temporal.') }
    }

    foreach ($userName in $createdUsers) {
        try { Remove-LocalUser -Name $userName -ErrorAction Stop }
        catch { $cleanupErrors.Add('No se pudo eliminar una cuenta temporal.') }
    }

    if ($tempDirectoryCreated -and (Test-Path -LiteralPath $tempRoot)) {
        try {
            $resolvedRunnerTemp = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $runnerTempPath).Path)
            $resolvedRunnerPrefix = $resolvedRunnerTemp.TrimEnd([char[]]@('\', '/')) + [IO.Path]::DirectorySeparatorChar
            $resolvedTempRoot = [IO.Path]::GetFullPath((Resolve-Path -LiteralPath $tempRoot).Path)
            if (-not $resolvedTempRoot.StartsWith($resolvedRunnerPrefix, [StringComparison]::OrdinalIgnoreCase)) {
                throw 'La ruta de limpieza no está dentro de RUNNER_TEMP.'
            }
            Remove-Item -LiteralPath $resolvedTempRoot -Recurse -Force -ErrorAction Stop
        }
        catch { $cleanupErrors.Add('No se pudieron eliminar de forma segura los archivos RDP temporales.') }
    }
}

if ($primaryError) { throw $primaryError }
if ($cleanupErrors.Count -gt 0) { throw ($cleanupErrors -join ' ') }
