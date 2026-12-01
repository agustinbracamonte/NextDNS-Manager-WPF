using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Xml;
using WfpDnsObserver.Core;

namespace WfpDnsObserver;

internal static class Program
{
    private const int UsageError = 2;
    private const int ObserverError = 3;
    private const int InconclusiveEnvironment = 5;

    private static async Task<int> Main(string[] args)
    {
        if (args.Length == 1 && args[0] is "--help" or "-h")
        {
            PrintUsage();
            return 0;
        }

        if (args.Length == 1 && args[0] == "--self-test")
        {
            try
            {
                RunSelfTest();
                Console.WriteLine("SELF-TEST-OK");
                return 0;
            }
            catch
            {
                Console.Error.WriteLine("SELF-TEST-FAIL");
                return ObserverError;
            }
        }

        if (!TryParseSnapshotArguments(args, out int windowSeconds))
        {
            Console.Error.WriteLine("Argumentos no válidos. Usa --help para ver el uso.");
            return UsageError;
        }

        try
        {
            string xml = await ReadNetEventsAsync(windowSeconds).ConfigureAwait(false);
            WfpDnsEventSnapshot snapshot = WfpDnsEventSnapshotParser.Parse(xml);
            Console.Write(snapshot.ToSanitizedText());
            Console.WriteLine();
            return 0;
        }
        catch (OperationCanceledException)
        {
            Console.Error.WriteLine("WFP-SNAPSHOT-ERROR category=timeout");
            return ObserverError;
        }
        catch (XmlException)
        {
            Console.Error.WriteLine("WFP-SNAPSHOT-ERROR category=unexpected_output");
            return ObserverError;
        }
        catch (NetshExitException exception)
        {
            WfpNetEventCollectionState collectionState = exception.ExitCode == 1
                ? TryReadCollectionState()
                : WfpNetEventCollectionState.Unknown;
            if (collectionState == WfpNetEventCollectionState.Disabled || exception.Diagnosis.IsInconclusive)
            {
                string reason = collectionState == WfpNetEventCollectionState.Disabled
                    ? "diagnostic_event_collection_disabled"
                    : exception.Diagnosis.Reason.ToString().ToLowerInvariant();
                Console.WriteLine($"WFP-SNAPSHOT-INCONCLUSIVE reason={reason} {exception.Diagnosis.ToSanitizedText()}");
                return InconclusiveEnvironment;
            }

            Console.Error.WriteLine($"WFP-SNAPSHOT-ERROR category=netsh exit_code={exception.ExitCode} event_logging={collectionState.ToString().ToLowerInvariant()} {exception.Diagnosis.ToSanitizedText()}");
            return ObserverError;
        }
        catch (Exception exception) when (exception is IOException or InvalidOperationException or System.ComponentModel.Win32Exception)
        {
            Console.Error.WriteLine($"WFP-SNAPSHOT-ERROR category=netsh exit_code={GetExitCode(exception)}");
            return ObserverError;
        }
    }

    private static bool TryParseSnapshotArguments(string[] args, out int windowSeconds)
    {
        windowSeconds = 60;
        if (args.Length == 1 && args[0] == "--snapshot")
            return true;

        if (args.Length == 3 && args[0] == "--snapshot" && args[1] == "--window-seconds" &&
            int.TryParse(args[2], NumberStyles.None, CultureInfo.InvariantCulture, out windowSeconds) &&
            windowSeconds is >= 1 and <= 3600)
        {
            return true;
        }

        return false;
    }

    private static async Task<string> ReadNetEventsAsync(int windowSeconds)
    {
        string outputPath = Path.Combine(Path.GetTempPath(), $"wfp-netevents-{Guid.NewGuid():N}.xml");
        try
        {
            using var process = new Process
            {
                StartInfo = new ProcessStartInfo
                {
                    FileName = "netsh.exe",
                    UseShellExecute = false,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    CreateNoWindow = true
                }
            };

            process.StartInfo.ArgumentList.Add("wfp");
            process.StartInfo.ArgumentList.Add("show");
            process.StartInfo.ArgumentList.Add("netevents");
            process.StartInfo.ArgumentList.Add($"file={outputPath}");
            process.StartInfo.ArgumentList.Add("remoteport=53");
            process.StartInfo.ArgumentList.Add($"timewindow={windowSeconds.ToString(CultureInfo.InvariantCulture)}");

            if (!process.Start())
                throw new IOException("Could not start netsh.");

            using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(15));
            Task<string> stdoutTask = process.StandardOutput.ReadToEndAsync(timeout.Token);
            Task<string> stderrTask = process.StandardError.ReadToEndAsync(timeout.Token);
            try
            {
                await process.WaitForExitAsync(timeout.Token).ConfigureAwait(false);
                string stdout = await stdoutTask.ConfigureAwait(false);
                string stderr = await stderrTask.ConfigureAwait(false);
                if (process.ExitCode != 0)
                {
                    string? output = File.Exists(outputPath)
                        ? await File.ReadAllTextAsync(outputPath, timeout.Token).ConfigureAwait(false)
                        : null;
                    NetshFailureDiagnosis diagnosis = NetshFailureSanitizer.Classify(stdout, stderr, output);
                    throw new NetshExitException(process.ExitCode, diagnosis);
                }

                if (!File.Exists(outputPath))
                    throw new IOException("netsh did not create its event output file.");

                return await File.ReadAllTextAsync(outputPath, timeout.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                try { process.Kill(entireProcessTree: true); } catch (InvalidOperationException) { }
                throw;
            }
        }
        finally
        {
            if (File.Exists(outputPath))
                File.Delete(outputPath);
        }
    }

    private static void RunSelfTest()
    {
        const string sid = "S-1-5-21-123456789-123456789-123456789-1001";
        const string xml = """
            <wfpEvents>
              <item><netEvent><header><ipProtocol>17</ipProtocol><localPort>53001</localPort><remotePort>53</remotePort><userId>S-1-5-21-123456789-123456789-123456789-1001</userId></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_DROP</type></netEvent></item>
              <item><netEvent><header><ipProtocol>6</ipProtocol><localPort>53002</localPort><remotePort>53</remotePort><userId>S-1-5-21-123456789-123456789-123456789-1001</userId></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_ALLOW</type></netEvent></item>
              <item><netEvent><header><ipProtocol>17</ipProtocol><localPort>53003</localPort><remotePort>53</remotePort></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_DROP</type></netEvent></item>
              <item><netEvent><header><ipProtocol>17</ipProtocol><localPort>53004</localPort><remotePort>443</remotePort><userId>S-1-5-18</userId></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_ALLOW</type></netEvent></item>
            </wfpEvents>
            """;

        WfpDnsEventSnapshot snapshot = WfpDnsEventSnapshotParser.Parse(xml);
        string sanitized = snapshot.ToSanitizedText();
        if (snapshot.TotalEvents != 3 || snapshot.UdpEvents != 2 || snapshot.TcpEvents != 1 ||
            snapshot.AllowedEvents != 1 || snapshot.DroppedEvents != 2 || snapshot.EventsWithoutUser != 1 ||
            snapshot.Users.Count != 1 || snapshot.Users[0] != new WfpUserAliasCount("User1", 2) ||
            sanitized.Contains(sid, StringComparison.Ordinal) || sanitized.Contains("53001", StringComparison.Ordinal))
        {
            throw new InvalidDataException("WFP observer parser self-test failed.");
        }
    }

    private static int GetExitCode(Exception exception) => exception is NetshExitException netsh ? netsh.ExitCode : -1;

    private static WfpNetEventCollectionState TryReadCollectionState()
    {
        IntPtr engine = IntPtr.Zero;
        IntPtr option = IntPtr.Zero;
        try
        {
            uint status = FwpmEngineOpen0(IntPtr.Zero, RpcCAuthnWinnt, IntPtr.Zero, IntPtr.Zero, out engine);
            if (status != 0 || engine == IntPtr.Zero)
                return WfpNetEventCollectionState.Unknown;

            status = FwpmEngineGetOption0(engine, FwpmEngineCollectNetEvents, out option);
            if (status != 0 || option == IntPtr.Zero)
                return WfpNetEventCollectionState.Unknown;

            uint dataType = unchecked((uint)Marshal.ReadInt32(option));
            int unionOffset = IntPtr.Size == 8 ? 8 : 4;
            uint value = unchecked((uint)Marshal.ReadInt32(option, unionOffset));
            return WfpNetEventCollectionStateDecoder.Decode(dataType, value);
        }
        catch (Exception exception) when (exception is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException)
        {
            return WfpNetEventCollectionState.Unknown;
        }
        finally
        {
            if (option != IntPtr.Zero)
                FwpmFreeMemory0(ref option);
            if (engine != IntPtr.Zero)
                _ = FwpmEngineClose0(engine);
        }
    }

    private static void PrintUsage()
    {
        Console.WriteLine("WFP DNS Observer (read-only)");
        Console.WriteLine("  --snapshot [--window-seconds <1..3600>]   Summarize matching WFP events for remote port 53.");
        Console.WriteLine("  --self-test                              Run an offline parser check.");
        Console.WriteLine("  --help                                   Show this help.");
        Console.WriteLine("The snapshot reads only the existing WFP event log; it does not enable logging or add filters.");
    }

    private sealed class NetshExitException(int exitCode, NetshFailureDiagnosis diagnosis) : IOException
    {
        public int ExitCode { get; } = exitCode;
        public NetshFailureDiagnosis Diagnosis { get; } = diagnosis;
    }

    private const uint RpcCAuthnWinnt = 10;
    private const uint FwpmEngineCollectNetEvents = 0;

    [DllImport("fwpuclnt.dll", ExactSpelling = true)]
    private static extern uint FwpmEngineOpen0(IntPtr serverName, uint authnService, IntPtr authIdentity, IntPtr session, out IntPtr engineHandle);

    [DllImport("fwpuclnt.dll", ExactSpelling = true)]
    private static extern uint FwpmEngineGetOption0(IntPtr engineHandle, uint option, out IntPtr value);

    [DllImport("fwpuclnt.dll", ExactSpelling = true)]
    private static extern void FwpmFreeMemory0(ref IntPtr memory);

    [DllImport("fwpuclnt.dll", ExactSpelling = true)]
    private static extern uint FwpmEngineClose0(IntPtr engineHandle);
}
