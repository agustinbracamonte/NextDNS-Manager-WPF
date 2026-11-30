param(
    [Parameter(Mandatory = $true)]
    [string] $ProbePath
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

try {
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    [Console]::Out.WriteLine("NDM_USER_SID=$sid")
    [Console]::Out.Flush()

    $startInfo = [Diagnostics.ProcessStartInfo]::new()
    $startInfo.FileName = $ProbePath
    $startInfo.UseShellExecute = $false
    $startInfo.CreateNoWindow = $true
    $startInfo.RedirectStandardInput = $true
    $startInfo.RedirectStandardOutput = $true
    $startInfo.RedirectStandardError = $true
    foreach ($argument in @('--profile-stdin', '--name', 'example.com', '--type', 'A', '--timeout-seconds', '15')) {
        $startInfo.ArgumentList.Add($argument)
    }

    $probeProcess = [Diagnostics.Process]::new()
    $probeProcess.StartInfo = $startInfo
    if (-not $probeProcess.Start()) { throw 'No se inició el proceso DoH.' }

    $stdoutTask = $probeProcess.StandardOutput.ReadToEndAsync()
    $stderrTask = $probeProcess.StandardError.ReadToEndAsync()
    $probeProcess.StandardInput.WriteLine('abcdef')
    $probeProcess.StandardInput.Close()
    if (-not $probeProcess.WaitForExit(25000)) {
        $probeProcess.Kill($true)
        throw 'La consulta DoH excedió el tiempo permitido.'
    }
    $probeOutput = $stdoutTask.GetAwaiter().GetResult()
    $probeError = $stderrTask.GetAwaiter().GetResult()
    if ($probeProcess.ExitCode -ne 0 -or
        $probeOutput.Trim() -cne 'Consulta DNS de prueba completada.' -or
        -not [string]::IsNullOrWhiteSpace($probeError)) {
        throw 'La consulta DoH de prueba falló.'
    }

    [Console]::Out.WriteLine('DOH-QUERY-OK')
    exit 0
}
catch {
    [Console]::Error.WriteLine('DOH-QUERY-FAIL')
    exit 125
}
finally {
    if ($probeProcess) { $probeProcess.Dispose() }
}
