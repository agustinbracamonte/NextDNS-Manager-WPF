$ErrorActionPreference = 'Stop'
if ($env:GITHUB_ACTIONS -ne 'true') { throw 'Esta prueba modifica servicios y solo puede ejecutarse en un runner aislado de GitHub Actions.' }
$setup = Join-Path $env:GITHUB_WORKSPACE 'artifacts\NextDNS-Manager-2.3.4-Setup-x64.exe'
$installDir = Join-Path $env:ProgramFiles 'NextDNS Manager'
$brokerExe = Join-Path $installDir 'service\NextDNSManager.Service.exe'
$cli = Join-Path $installDir 'nextdns.exe'
$registry = 'HKLM:\SOFTWARE\NextDNSManager'
$originalImage = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\NextDNSManagerBroker').ImagePath
$original = Get-ItemProperty -LiteralPath $registry
$snapshot = '{"Version":2,"Adapters":[{"InterfaceId":"{00000000-0000-0000-0000-000000000123}","IPv4Supported":true,"IPv6Supported":false,"IPv4NameServers":[],"IPv6NameServers":[]}]}'
$cliCreated = $false
try {
    if (Get-Service nextdns -ErrorAction SilentlyContinue) { throw 'El runner ya contiene otro servicio nextdns.' }
    & $cli install '-profile=abcdef' '-auto-activate=false' '-report-client-info=false' '-setup-router=false' '-listen=127.0.0.1:53' '-listen=[::1]:53'
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo preparar el motor de prueba.' }
    $cliCreated = $true
    (Get-Service nextdns -ErrorAction Stop).WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds(30))
    Stop-Service NextDNSManagerBroker -ErrorAction Stop
    (Get-Service NextDNSManagerBroker).WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Stopped, [TimeSpan]::FromSeconds(30))
    Set-ItemProperty -LiteralPath $registry -Name DnsSnapshot -Value $snapshot
    Set-ItemProperty -LiteralPath $registry -Name Enabled -Value 'false'
    Remove-Item -LiteralPath $brokerExe -Force

    & sc.exe config NextDNSManagerBroker binPath= 'C:\Windows\System32\not-our-broker.exe' | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo preparar el registro ajeno.' }
    $attempt = Start-Process $setup -ArgumentList '/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART' -Wait -PassThru
    if ($attempt.ExitCode -eq 0) { throw 'Se aceptó una ruta de servicio ajena.' }
    if ((Get-ItemProperty -LiteralPath $registry).DnsSnapshot -cne $snapshot) { throw 'La instalación rechazada modificó la copia DNS.' }
    if (Test-Path -LiteralPath $brokerExe) { throw 'La instalación rechazada reemplazó el ejecutable.' }

    & sc.exe config NextDNSManagerBroker binPath= $originalImage | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'No se pudo restaurar la ruta de prueba.' }
    $repair = Start-Process $setup -ArgumentList '/VERYSILENT','/SUPPRESSMSGBOXES','/NORESTART' -Wait -PassThru
    if ($repair.ExitCode -ne 0) { throw "La reparación terminó con código $($repair.ExitCode)." }
    & (Join-Path $env:GITHUB_WORKSPACE 'scripts\Test-InstallLayout.ps1') -Directory $installDir
    if ((Get-Service NextDNSManagerBroker).Status -ne 'Running') { throw 'El broker reparado no está activo.' }
    if ((Get-Service nextdns).Status -ne 'Running') { throw 'La reparación detuvo el motor NextDNS.' }
    if ((Get-ItemProperty -LiteralPath $registry).DnsSnapshot -cne $snapshot) { throw 'La reparación perdió o modificó la copia DNS.' }
    Write-Output 'PASS: se rechazó la ruta ajena y se reparó el broker ausente conservando el motor y la copia DNS.'
}
finally {
    if (Get-Service NextDNSManagerBroker -ErrorAction SilentlyContinue) {
        Stop-Service NextDNSManagerBroker -ErrorAction SilentlyContinue
        & sc.exe config NextDNSManagerBroker binPath= $originalImage | Out-Null
    }
    foreach ($name in @('DnsSnapshot','Enabled')) {
        if ($original.PSObject.Properties.Name -contains $name) { Set-ItemProperty -LiteralPath $registry -Name $name -Value $original.$name }
        else { Remove-ItemProperty -LiteralPath $registry -Name $name -ErrorAction SilentlyContinue }
    }
    if ($cliCreated) {
        Stop-Service nextdns -ErrorAction SilentlyContinue
        & sc.exe delete nextdns | Out-Null
    }
    if ((Get-Service NextDNSManagerBroker -ErrorAction SilentlyContinue) -and (Test-Path -LiteralPath $brokerExe)) {
        Start-Service NextDNSManagerBroker -ErrorAction Stop
    }
}
