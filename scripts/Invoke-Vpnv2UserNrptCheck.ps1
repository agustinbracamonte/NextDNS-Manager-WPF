param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('Target', 'Control', 'Cleanup')]
    [string] $Mode,

    [Parameter(Mandatory = $true)]
    [string] $ExpectedSid,

    [Parameter(Mandatory = $true)]
    [string] $ProfileName,

    [Parameter(Mandatory = $true)]
    [string] $Namespace,

    [Parameter(Mandatory = $true)]
    [string] $QueryName,

    [Parameter(Mandatory = $true)]
    [string] $ExpectedAddress,

    [Parameter(Mandatory = $true)]
    [string] $ResultPath
)

$ErrorActionPreference = 'Stop'
$outcome = "FAIL mode=$($Mode.ToLowerInvariant()) category=check_failed"

function Write-Outcome {
    param(
        [Parameter(Mandatory = $true)][string] $Value,
        [Parameter(Mandatory = $true)][int] $ExitCode
    )
    [IO.File]::WriteAllText($ResultPath, $Value, [Text.Encoding]::ASCII)
    exit $ExitCode
}

try {
    $identity = [Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $identity.User -or $identity.User.Value -ne $ExpectedSid) {
        Write-Outcome -Value "FAIL mode=$($Mode.ToLowerInvariant()) category=wrong_user_context" -ExitCode 21
    }

    $vpnProfile = @(Get-VpnConnection -Name $ProfileName -ErrorAction SilentlyContinue)
    $effectiveRules = @(Get-DnsClientNrptPolicy -Effective -ErrorAction Stop)
    $matchingRules = @($effectiveRules | Where-Object {
        $ruleNamespaces = @($_.Namespace | ForEach-Object { [string]$_ })
        @($ruleNamespaces | Where-Object { $_.TrimEnd('.') -ieq $Namespace.TrimEnd('.') }).Count -gt 0
    })

    switch ($Mode) {
        'Target' {
            if ($vpnProfile.Count -ne 1) {
                Write-Outcome -Value 'FAIL mode=target category=profile_missing' -ExitCode 22
            }
            if ($vpnProfile[0].ConnectionStatus -and $vpnProfile[0].ConnectionStatus -ne 'Disconnected') {
                Write-Outcome -Value 'FAIL mode=target category=unexpected_connection_state' -ExitCode 23
            }
            if ($matchingRules.Count -ne 1) {
                Write-Outcome -Value 'FAIL mode=target category=nrpt_missing_or_ambiguous' -ExitCode 24
            }
            $nameServers = @($matchingRules[0].NameServers | ForEach-Object { [string]$_ })
            if (@($nameServers | Where-Object { $_ -eq '127.0.0.1' }).Count -ne 1) {
                Write-Outcome -Value 'FAIL mode=target category=wrong_nrpt_server' -ExitCode 25
            }

            $answers = @(Resolve-DnsName -Name $QueryName -Type A -DnsOnly -NoHostsFile -ErrorAction Stop |
                Where-Object { $_.Type -eq 'A' -and $_.IPAddress } |
                ForEach-Object { [string]$_.IPAddress })
            if (@($answers | Where-Object { $_ -eq $ExpectedAddress }).Count -lt 1) {
                Write-Outcome -Value 'FAIL mode=target category=wrong_dns_answer' -ExitCode 26
            }
            Write-Outcome -Value 'PASS mode=target profile_disconnected=true nrpt_persistent=true dns=loopback' -ExitCode 0
        }
        'Control' {
            if ($vpnProfile.Count -ne 0) {
                Write-Outcome -Value 'FAIL mode=control category=profile_visible_to_other_sid' -ExitCode 27
            }
            if ($matchingRules.Count -ne 0) {
                Write-Outcome -Value 'FAIL mode=control category=nrpt_visible_to_other_sid' -ExitCode 28
            }
            Write-Outcome -Value 'PASS mode=control profile_absent=true nrpt_absent=true' -ExitCode 0
        }
        'Cleanup' {
            if ($vpnProfile.Count -ne 0) {
                Write-Outcome -Value 'FAIL mode=cleanup category=profile_remains' -ExitCode 29
            }
            if ($matchingRules.Count -ne 0) {
                Write-Outcome -Value 'FAIL mode=cleanup category=nrpt_remains' -ExitCode 30
            }
            Write-Outcome -Value 'PASS mode=cleanup profile_absent=true nrpt_absent=true' -ExitCode 0
        }
    }
}
catch {
    $category = switch ($_.Exception.GetType().Name) {
        'UnauthorizedAccessException' { 'access_denied' }
        'CommandNotFoundException' { 'cmdlet_unavailable' }
        'CimException' { 'cim_query_failed' }
        'DnsResponseException' { 'dns_query_failed' }
        'SocketException' { 'dns_query_failed' }
        default { 'check_failed' }
    }
    Write-Outcome -Value "FAIL mode=$($Mode.ToLowerInvariant()) category=$category" -ExitCode 31
}

Write-Outcome -Value "FAIL mode=$($Mode.ToLowerInvariant()) category=invalid_mode" -ExitCode 32
