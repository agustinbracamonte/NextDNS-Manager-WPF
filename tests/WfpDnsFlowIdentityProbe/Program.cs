using System.Net;
using System.Net.Sockets;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Principal;
using System.Text;

namespace WfpDnsFlowIdentityProbe;

internal static class Program
{
    private const ushort DnsTypeA = 1;
    private const ushort DnsClassIn = 1;
    private const ulong DnsQueryBypassCache = 0x00000008;
    private const ulong DnsQueryNoHostsFile = 0x00000040;
    private const ulong DnsQueryTreatAsFqdn = 0x00001000;
    private const int DnsFreeRecordList = 1;
    private const int DnsRecordTypeOffset = 16;
    private const int DnsRecordDataOffset = 32;
    private const int DnsAddrArrayHeaderSize = 32;
    private const int DnsAddrSize = 64;
    private static readonly IPAddress[] Sentinels =
    [
        IPAddress.Parse("192.0.2.11"),
        IPAddress.Parse("192.0.2.22")
    ];

    private static int Main(string[] args)
    {
        try
        {
            if (args.Length == 6 && args[0] == "--server")
                return RunServer(args[1], args[2], args[3], args[4], args[5]);

            if (args.Length == 6 && args[0] is "--dns-api" or "--direct-udp")
                return RunClient(args[0], args[1], args[2], args[3], args[4], args[5]);

            if (args.Length == 4 && args[0] == "--default-resolver")
                return RunDefaultResolver(args[1], args[2], args[3]);

            Console.Error.WriteLine("Usage: --server <loopback-ip> <sentinel-index> <name.invalid> <ready-file> <stop-file> | --dns-api|--direct-udp <loopback-ip> <name.invalid> <sentinel-index> <ready-file> <release-file> | --default-resolver <random-name.invalid> <ready-file> <release-file>");
            return 2;
        }
        catch (Exception exception)
        {
            string category = exception switch
            {
                SocketException => "socket",
                UnauthorizedAccessException => "access_denied",
                DllNotFoundException => "dnsapi_missing",
                BadImageFormatException => "architecture",
                InvalidDataException => "invalid_dns_reply",
                ArgumentException => "invalid_argument",
                IOException => "io",
                _ => "unexpected"
            };
            Console.Error.WriteLine($"WFP-FLOW-PROBE-FAIL category={category}");
            return 1;
        }
    }

    private static int RunServer(string listenText, string sentinelText, string queryName, string readyFile, string stopFile)
    {
        IPAddress listenAddress = IPAddress.Parse(listenText);
        int sentinelIndex = ParseSentinelIndex(sentinelText);
        string normalizedName = NormalizeName(queryName);
        if (!IPAddress.IsLoopback(listenAddress) || !IsReservedTestName(normalizedName))
            throw new ArgumentException("The fake DNS service accepts only loopback and reserved .invalid names.");

        using var server = new UdpClient(new IPEndPoint(listenAddress, 53));
        server.Client.ReceiveTimeout = 250;
        Directory.CreateDirectory(Path.GetDirectoryName(readyFile)!);
        File.WriteAllText(readyFile, $"pid={Environment.ProcessId}", Encoding.ASCII);
        Console.WriteLine($"NDM_WFP_SERVER_PID={Environment.ProcessId}");

        while (!File.Exists(stopFile))
        {
            try
            {
                IPEndPoint source = new(IPAddress.Any, 0);
                byte[] request = server.Receive(ref source);
                if (!IPAddress.IsLoopback(source.Address) ||
                    !TryCreateResponse(request, normalizedName, Sentinels[sentinelIndex], out byte[] response))
                    continue;

                server.Send(response, response.Length, source);
            }
            catch (SocketException exception) when (exception.SocketErrorCode is SocketError.TimedOut or SocketError.WouldBlock)
            {
                // Poll a private marker; the worker never changes host DNS settings.
            }
        }

        return 0;
    }

    private static int RunClient(string mode, string serverText, string queryName, string sentinelText, string readyFile, string releaseFile)
    {
        IPAddress serverAddress = IPAddress.Parse(serverText);
        int sentinelIndex = ParseSentinelIndex(sentinelText);
        string normalizedName = NormalizeName(queryName);
        if (!IPAddress.IsLoopback(serverAddress) || !IsReservedTestName(normalizedName))
            throw new ArgumentException("The query worker accepts only loopback and reserved .invalid names.");

        if (mode == "--dns-api")
        {
            string answer = QueryWithDnsApi(serverAddress, normalizedName);
            CheckSentinel(answer, sentinelIndex);
        }
        else
        {
            string answer = QueryWithDirectUdp(serverAddress, normalizedName);
            CheckSentinel(answer, sentinelIndex);
        }

        string sid = WindowsIdentity.GetCurrent().User?.Value ?? throw new InvalidOperationException("The probe process has no user SID.");
        string sessionId = Process.GetCurrentProcess().SessionId.ToString(System.Globalization.CultureInfo.InvariantCulture);
        string marker = $"pid={Environment.ProcessId}{Environment.NewLine}sid={sid}{Environment.NewLine}session_id={sessionId}{Environment.NewLine}mode={mode[2..]}";
        Directory.CreateDirectory(Path.GetDirectoryName(readyFile)!);
        File.WriteAllText(readyFile, marker, Encoding.ASCII);
        Console.WriteLine($"NDM_WFP_PROBE_READY mode={mode[2..]} pid={Environment.ProcessId}");

        DateTime deadline = DateTime.UtcNow.AddSeconds(90);
        while (!File.Exists(releaseFile) && DateTime.UtcNow < deadline)
            Thread.Sleep(100);
        if (!File.Exists(releaseFile))
            throw new TimeoutException("The identity probe was not released by the runner script.");

        return 0;
    }

    private static int RunDefaultResolver(string queryName, string readyFile, string releaseFile)
    {
        string normalizedName = NormalizeName(queryName);
        if (!IsReservedTestName(normalizedName))
            throw new ArgumentException("The default-resolver probe accepts only a random .invalid name.");

        // A per-run unique name avoids relying on a prior positive or negative cache entry.
        // This intentionally uses the runner's configured resolver without changing it.
        string resolverResult;
        try
        {
            IPAddress[] answers = Dns.GetHostAddresses(normalizedName + ".");
            resolverResult = answers.Length == 0 ? "empty" : "resolved";
        }
        catch (SocketException)
        {
            resolverResult = "resolver_error";
        }

        string sid = WindowsIdentity.GetCurrent().User?.Value ?? throw new InvalidOperationException("The probe process has no user SID.");
        string sessionId = Process.GetCurrentProcess().SessionId.ToString(System.Globalization.CultureInfo.InvariantCulture);
        string marker = $"pid={Environment.ProcessId}{Environment.NewLine}sid={sid}{Environment.NewLine}session_id={sessionId}{Environment.NewLine}mode=default-resolver{Environment.NewLine}resolver_result={resolverResult}";
        Directory.CreateDirectory(Path.GetDirectoryName(readyFile)!);
        File.WriteAllText(readyFile, marker, Encoding.ASCII);
        Console.WriteLine($"NDM_WFP_DEFAULT_RESOLVER_READY pid={Environment.ProcessId} result={resolverResult}");

        DateTime deadline = DateTime.UtcNow.AddSeconds(90);
        while (!File.Exists(releaseFile) && DateTime.UtcNow < deadline)
            Thread.Sleep(100);
        if (!File.Exists(releaseFile))
            throw new TimeoutException("The default-resolver probe was not released by the runner script.");

        return 0;
    }

    private static string QueryWithDnsApi(IPAddress serverAddress, string queryName)
    {
        IntPtr queryNamePointer = IntPtr.Zero;
        IntPtr serverList = IntPtr.Zero;
        IntPtr records = IntPtr.Zero;
        try
        {
            queryNamePointer = Marshal.StringToHGlobalUni(queryName + ".");
            serverList = AllocateDnsServerList(serverAddress);
            var request = new DnsQueryRequest
            {
                Version = 1,
                QueryName = queryNamePointer,
                QueryType = DnsTypeA,
                QueryOptions = DnsQueryBypassCache | DnsQueryNoHostsFile | DnsQueryTreatAsFqdn,
                DnsServerList = serverList,
                InterfaceIndex = 0,
                QueryCompletionCallback = IntPtr.Zero,
                QueryContext = IntPtr.Zero
            };
            var result = new DnsQueryResult { Version = 1 };
            int status = DnsQueryEx(ref request, ref result, IntPtr.Zero);
            records = result.QueryRecords;
            if (status != 0 || result.QueryStatus != 0 || records == IntPtr.Zero)
                throw new InvalidDataException("DnsQueryEx did not return an A record.");

            for (IntPtr record = records; record != IntPtr.Zero; record = Marshal.ReadIntPtr(record))
            {
                if (Marshal.ReadInt16(record, DnsRecordTypeOffset) != DnsTypeA)
                    continue;
                byte[] bytes = new byte[4];
                Marshal.Copy(IntPtr.Add(record, DnsRecordDataOffset), bytes, 0, bytes.Length);
                return new IPAddress(bytes).ToString();
            }

            throw new InvalidDataException("DnsQueryEx returned no A answer.");
        }
        finally
        {
            if (records != IntPtr.Zero) DnsFree(records, DnsFreeRecordList);
            if (serverList != IntPtr.Zero) Marshal.FreeHGlobal(serverList);
            if (queryNamePointer != IntPtr.Zero) Marshal.FreeHGlobal(queryNamePointer);
        }
    }

    private static string QueryWithDirectUdp(IPAddress serverAddress, string queryName)
    {
        ushort id = (ushort)RandomNumberGenerator.GetInt32(1, ushort.MaxValue);
        byte[] query = BuildQuery(id, queryName);
        using var client = new UdpClient(AddressFamily.InterNetwork);
        client.Client.ReceiveTimeout = 5000;
        client.Send(query, query.Length, new IPEndPoint(serverAddress, 53));
        IPEndPoint remote = new(IPAddress.Any, 0);
        byte[] response = client.Receive(ref remote);
        if (!remote.Address.Equals(serverAddress) || remote.Port != 53 || !TryReadAResponse(response, id, queryName, out string answer))
            throw new InvalidDataException("The direct UDP control received an unexpected DNS reply.");
        return answer;
    }

    private static byte[] BuildQuery(ushort id, string queryName)
    {
        using var stream = new MemoryStream();
        WriteUInt16(stream, id);
        WriteUInt16(stream, 0x0100);
        WriteUInt16(stream, 1);
        WriteUInt16(stream, 0);
        WriteUInt16(stream, 0);
        WriteUInt16(stream, 0);
        WriteName(stream, queryName);
        WriteUInt16(stream, DnsTypeA);
        WriteUInt16(stream, DnsClassIn);
        return stream.ToArray();
    }

    private static void WriteName(Stream stream, string name)
    {
        foreach (string label in name.Split('.'))
        {
            byte[] bytes = Encoding.ASCII.GetBytes(label);
            if (bytes.Length is < 1 or > 63)
                throw new ArgumentException("A DNS label must contain between 1 and 63 ASCII bytes.");
            stream.WriteByte((byte)bytes.Length);
            stream.Write(bytes);
        }
        stream.WriteByte(0);
    }

    private static bool TryCreateResponse(byte[] request, string expectedName, IPAddress sentinel, out byte[] response)
    {
        response = [];
        if (request.Length < 17 || ReadUInt16(request, 4) != 1 ||
            !TryReadQuestion(request, out string qname, out int questionEnd) ||
            !string.Equals(qname, expectedName, StringComparison.OrdinalIgnoreCase) ||
            ReadUInt16(request, questionEnd - 4) != DnsTypeA || ReadUInt16(request, questionEnd - 2) != DnsClassIn)
            return false;

        int questionLength = questionEnd - 12;
        response = new byte[12 + questionLength + 16];
        request.AsSpan(0, 2).CopyTo(response);
        WriteUInt16(response, 2, 0x8180);
        WriteUInt16(response, 4, 1);
        WriteUInt16(response, 6, 1);
        request.AsSpan(12, questionLength).CopyTo(response.AsSpan(12));
        int answer = 12 + questionLength;
        response[answer] = 0xC0;
        response[answer + 1] = 0x0C;
        WriteUInt16(response, answer + 2, DnsTypeA);
        WriteUInt16(response, answer + 4, DnsClassIn);
        WriteUInt32(response, answer + 6, 5);
        WriteUInt16(response, answer + 10, 4);
        sentinel.GetAddressBytes().CopyTo(response, answer + 12);
        return true;
    }

    private static bool TryReadAResponse(byte[] response, ushort expectedId, string expectedName, out string answer)
    {
        answer = string.Empty;
        if (response.Length < 17 || ReadUInt16(response, 0) != expectedId ||
            (ReadUInt16(response, 2) & 0x800F) != 0x8000 || ReadUInt16(response, 6) < 1 ||
            !TryReadQuestion(response, out string qname, out int questionEnd) ||
            !string.Equals(qname, expectedName, StringComparison.OrdinalIgnoreCase))
            return false;

        int cursor = questionEnd;
        ushort answerCount = ReadUInt16(response, 6);
        for (int index = 0; index < answerCount; index++)
        {
            if (cursor + 12 > response.Length) return false;
            if ((response[cursor] & 0xC0) == 0xC0)
                cursor += 2;
            else
            {
                while (cursor < response.Length && response[cursor] != 0)
                    cursor += 1 + response[cursor];
                cursor++;
            }

            if (cursor + 10 > response.Length) return false;
            ushort type = ReadUInt16(response, cursor);
            ushort dataLength = ReadUInt16(response, cursor + 8);
            cursor += 10;
            if (cursor + dataLength > response.Length) return false;
            if (type == DnsTypeA && dataLength == 4)
            {
                answer = new IPAddress(response.AsSpan(cursor, 4)).ToString();
                return true;
            }
            cursor += dataLength;
        }
        return false;
    }

    private static bool TryReadQuestion(byte[] packet, out string qname, out int questionEnd)
    {
        qname = string.Empty;
        questionEnd = 0;
        int cursor = 12;
        var labels = new List<string>();
        while (cursor < packet.Length)
        {
            int length = packet[cursor++];
            if (length == 0) break;
            if ((length & 0xC0) != 0 || length > 63 || cursor + length > packet.Length) return false;
            labels.Add(Encoding.ASCII.GetString(packet, cursor, length));
            cursor += length;
        }
        if (cursor + 4 > packet.Length) return false;
        questionEnd = cursor + 4;
        qname = string.Join('.', labels).ToLowerInvariant();
        return true;
    }

    private static IntPtr AllocateDnsServerList(IPAddress address)
    {
        IntPtr memory = Marshal.AllocHGlobal(DnsAddrArrayHeaderSize + DnsAddrSize);
        for (int offset = 0; offset < DnsAddrArrayHeaderSize + DnsAddrSize; offset += sizeof(int))
            Marshal.WriteInt32(memory, offset, 0);
        Marshal.WriteInt32(memory, 0, 1);
        Marshal.WriteInt32(memory, 4, 1);
        Marshal.WriteInt16(memory, 12, (short)AddressFamily.InterNetwork);
        int sockaddr = DnsAddrArrayHeaderSize;
        Marshal.WriteInt16(memory, sockaddr, (short)AddressFamily.InterNetwork);
        Marshal.WriteInt16(memory, sockaddr + 2, unchecked((short)IPAddress.HostToNetworkOrder((short)53)));
        byte[] bytes = address.GetAddressBytes();
        for (int i = 0; i < bytes.Length; i++) Marshal.WriteByte(memory, sockaddr + 4 + i, bytes[i]);
        return memory;
    }

    private static void CheckSentinel(string text, int index)
    {
        if (!IPAddress.TryParse(text, out IPAddress? answer) || !answer.Equals(Sentinels[index]))
            throw new InvalidDataException("The DNS query returned the wrong reserved sentinel.");
    }

    private static int ParseSentinelIndex(string value) => value switch
    {
        "0" => 0,
        "1" => 1,
        _ => throw new ArgumentException("The sentinel index must be 0 or 1.")
    };

    private static string NormalizeName(string value) => value.Trim().TrimEnd('.').ToLowerInvariant();

    private static bool IsReservedTestName(string value) => value.EndsWith(".invalid", StringComparison.OrdinalIgnoreCase) && value.Length <= 253;

    private static ushort ReadUInt16(byte[] data, int offset) => (ushort)((data[offset] << 8) | data[offset + 1]);

    private static void WriteUInt16(Stream stream, ushort value)
    {
        stream.WriteByte((byte)(value >> 8));
        stream.WriteByte((byte)value);
    }

    private static void WriteUInt16(byte[] data, int offset, int value)
    {
        data[offset] = (byte)(value >> 8);
        data[offset + 1] = (byte)value;
    }

    private static void WriteUInt32(byte[] data, int offset, uint value)
    {
        data[offset] = (byte)(value >> 24);
        data[offset + 1] = (byte)(value >> 16);
        data[offset + 2] = (byte)(value >> 8);
        data[offset + 3] = (byte)value;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DnsQueryRequest
    {
        public uint Version;
        public IntPtr QueryName;
        public ushort QueryType;
        public ulong QueryOptions;
        public IntPtr DnsServerList;
        public uint InterfaceIndex;
        public IntPtr QueryCompletionCallback;
        public IntPtr QueryContext;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct DnsQueryResult
    {
        public uint Version;
        public int QueryStatus;
        public ulong QueryOptions;
        public IntPtr QueryRecords;
        public IntPtr Reserved;
    }

    [DllImport("dnsapi.dll", ExactSpelling = true)]
    private static extern int DnsQueryEx(ref DnsQueryRequest queryRequest, ref DnsQueryResult queryResults, IntPtr cancelHandle);

    [DllImport("dnsapi.dll")]
    private static extern void DnsFree(IntPtr data, int freeType);
}
