param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Install', 'Remove')]
    [string] $Operation,

    [Parameter(Mandatory = $true)]
    [string] $UserSid,

    [Parameter(Mandatory = $true)]
    [string] $ProfileName,

    [Parameter(Mandatory = $true)]
    [string] $XmlPath,

    [Parameter(Mandatory = $true)]
    [string] $ResultPath
)

$ErrorActionPreference = 'Stop'
$phase = 'system_identity'
$outcome = "FAIL action=$($Operation.ToLowerInvariant()) phase=unhandled category=worker_failed"

function Get-SafeCategory {
    param([Parameter(Mandatory = $true)][Exception] $Exception)
    switch ($Exception.GetType().Name) {
        'UnauthorizedAccessException' { 'access_denied' }
        'CimException' { 'wmi_bridge' }
        'ManagementException' { 'wmi_bridge' }
        'FileNotFoundException' { 'input_missing' }
        'ArgumentException' { 'invalid_argument' }
        'TypeLoadException' { 'cim_api_unavailable' }
        default { 'worker_failed' }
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

try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $identity.IsSystem) {
        throw [UnauthorizedAccessException]::new('SYSTEM context is required.')
    }

    $phase = 'validate_sid'
    if ($UserSid -notmatch '^S-1-5-21-(?:\d+-){2}\d+-\d+$') {
        throw [ArgumentException]::new('The target SID is not a local user SID.')
    }

    $phase = 'validate_profile_name'
    if ($ProfileName -notmatch '^[A-Za-z0-9-]{1,64}$') {
        throw [ArgumentException]::new('The profile name is outside the test format.')
    }

    $phase = 'wmi_class_lookup'
    $namespaceName = 'root\cimv2\mdm\dmmap'
    $className = 'MDM_VPNv2_01'
    $null = Get-CimClass -Namespace $namespaceName -ClassName $className -ErrorAction Stop

    $phase = 'create_cim_options'
    $options = New-Object Microsoft.Management.Infrastructure.Options.CimOperationOptions

    $phase = 'set_user_context'
    $options.SetCustomOption('PolicyPlatformContext_PrincipalContext_Type', 'PolicyPlatform_UserContext', $false)
    $options.SetCustomOption('PolicyPlatformContext_PrincipalContext_Id', $UserSid, $false)

    $phase = 'create_cim_session'
    $session = New-CimSession -ErrorAction Stop
    $parentId = './Vendor/MSFT/VPNv2'

    if ($Operation -eq 'Install') {
        $phase = 'read_profile_xml'
        if (-not (Test-Path -LiteralPath $XmlPath -PathType Leaf)) {
            throw [IO.FileNotFoundException]::new('The temporary profile XML is missing.')
        }
        $profileXml = [IO.File]::ReadAllText($XmlPath)
        $profileXml = $profileXml.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;')

        $phase = 'create_profile'
        $instance = New-Object Microsoft.Management.Infrastructure.CimInstance $className, $namespaceName
        $instance.CimInstanceProperties.Add([Microsoft.Management.Infrastructure.CimProperty]::Create('ParentID', $parentId, 'String', 'Key'))
        $instance.CimInstanceProperties.Add([Microsoft.Management.Infrastructure.CimProperty]::Create('InstanceID', $ProfileName, 'String', 'Key'))
        $instance.CimInstanceProperties.Add([Microsoft.Management.Infrastructure.CimProperty]::Create('ProfileXML', $profileXml, 'String', 'Property'))
        $null = $session.CreateInstance($namespaceName, $instance, $options)
        $outcome = 'PASS action=install'
    }
    else {
        $phase = 'enumerate_profiles'
        $instances = @($session.EnumerateInstances($namespaceName, $className, $options) | Where-Object {
            $_.ParentID -eq $parentId -and $_.InstanceID -eq $ProfileName
        })

        $phase = 'delete_profile'
        foreach ($instance in $instances) {
            $null = $session.DeleteInstance($namespaceName, $instance, $options)
        }
        $outcome = 'PASS action=remove'
    }
}
catch {
    $category = Get-SafeCategory -Exception $_.Exception
    $details = Get-SafeExceptionDetails -Exception $_.Exception
    $outcome = "FAIL action=$($Operation.ToLowerInvariant()) phase=$phase category=$category exception=$($details.ExceptionType) root=$($details.RootType) hresult=$($details.HResult)"
}
finally {
    if ($session) {
        try { $session.Dispose() } catch { }
    }
    if ($options) {
        try { $options.Dispose() } catch { }
    }
    try {
        [IO.File]::WriteAllText($ResultPath, $outcome, [Text.Encoding]::ASCII)
    }
    catch {
        exit 2
    }
}

if ($outcome.StartsWith('PASS ', [StringComparison]::Ordinal)) { exit 0 }
exit 1
