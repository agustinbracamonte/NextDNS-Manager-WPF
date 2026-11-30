using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Principal;
using System.Text;

namespace DnsClientIsolationProbe;

internal static class Program
{
    private const int DnsTypeA = 1;
    private const int DnsClassIn = 1;
    private const ulong DnsQueryBypassCache = 0x00000008;
    private const ulong DnsQueryNoHostsFile = 0x00000040;
    private const ulong DnsQueryTreatAsFqdn = 0x00001000;
    private const int DnsFreeRecordList = 1;
    private const int DnsRecordTypeOffset = 16;
    private const int DnsRecordDataOffset = 32;
    private const int DnsAddrArrayHeaderSize = 32;
    private const int DnsAddrSize = 64;

    private static int Main(string[] args)
    {
        try
        {
            if (args.Length == 6 && args[0] == "--server")
            {
                return RunServer(args[1], args[2], args[3], args[4], args[5]);
            }

            if (args.Length == 5 && args[0] == "--query")
            {
                return RunQuery(args[1], args[2], args[3], int.Parse(args[4], System.Globalization.CultureInfo.InvariantCulture));
            }

            Console.Error.WriteLine("Usage: --server <loopback-ip> <answer-ip> <ready-file> <stop-file> <log-file> | --query <server-ip> <qname> <expected-ip> <count>");
            return 2;
        }
        catch (Exception exception)
        {
            string category = exception switch
            {
                DnsApiStatusException => "dnsapi_status",
                SocketException => "socket",
                UnauthorizedAccessException => "access_denied",
                DllNotFoundException => "dnsapi_missing",
                BadImageFormatException => "architecture",
                InvalidDataException => "invalid_dns_reply",
                ArgumentException => "invalid_argument",
                IOException => "io",
                _ => "unexpected"
            };
            if (exception is DnsApiStatusException statusException)
            {
                Console.Error.WriteLine($"DNSCLIENT-PROBE-FAIL category={category};dns_status={statusException.DnsStatus};query_status={statusException.QueryStatus}");
            }
            else
            {
                Console.Error.WriteLine($"DNSCLIENT-PROBE-FAIL category={category}");
            }
            return 1;
        }
    }

    private static int RunServer(string listenText, string answerText, string readyFile, string stopFile, string logFile)
    {
        IPAddress listenAddress = IPAddress.Parse(listenText);
        IPAddress answerAddress = IPAddress.Parse(answerText);
        if (!IPAddress.IsLoopback(listenAddress) || answerAddress.AddressFamily != AddressFamily.InterNetwork)
        {
            throw new ArgumentException("The fake DNS server only binds loopback IPv4 and returns IPv4 A records.");
        }

        using var server = new UdpClient(new IPEndPoint(listenAddress, 53));
        server.Client.ReceiveTimeout = 250;
        Directory.CreateDirectory(Path.GetDirectoryName(readyFile)!);
        File.WriteAllText(readyFile, "ready", Encoding.ASCII);

        while (!File.Exists(stopFile))
        {
            try
            {
                IPEndPoint source = new(IPAddress.Any, 0);
                byte[] request = server.Receive(ref source);
                if (!TryCreateAResponse(request, answerAddress, out byte[] response, out string qname))
                {
                    continue;
                }

                server.Send(response, response.Length, source);
                string line = $"qname={qname};type=A;source={source.Address}:{source.Port}";
                File.AppendAllText(logFile, line + Environment.NewLine, Encoding.ASCII);
            }
            catch (SocketException exception) when (exception.SocketErrorCode is SocketError.TimedOut or SocketError.WouldBlock)
            {
                // Poll the stop marker without introducing a system-wide DNS change.
            }
        }

        return 0;
    }

    private static bool TryCreateAResponse(byte[] request, IPAddress answerAddress, out byte[] response, out string qname)
    {
        response = [];
        qname = string.Empty;
        if (request.Length < 17 || ReadUInt16BigEndian(request, 4) != 1)
        {
            return false;
        }

        int cursor = 12;
        var labels = new List<string>();
        while (cursor < request.Length)
        {
            int length = request[cursor++];
            if (length == 0) break;
            if ((length & 0xC0) != 0 || length > 63 || cursor + length > request.Length)
            {
                return false;
            }
            labels.Add(Encoding.ASCII.GetString(request, cursor, length));
            cursor += length;
        }

        if (cursor + 4 > request.Length || ReadUInt16BigEndian(request, cursor) != DnsTypeA ||
            ReadUInt16BigEndian(request, cursor + 2) != DnsClassIn)
        {
            return false;
        }

        qname = string.Join('.', labels).ToLowerInvariant();
        int questionLength = cursor + 4 - 12;
        response = new byte[12 + questionLength + 16];
        request.AsSpan(0, 2).CopyTo(response.AsSpan(0, 2));
        ushort queryFlags = ReadUInt16BigEndian(request, 2);
        WriteUInt16BigEndian(response, 2, (ushort)(0x8400 | (queryFlags & 0x0100)));
        WriteUInt16BigEndian(response, 4, 1);
        WriteUInt16BigEndian(response, 6, 1);
        request.AsSpan(12, questionLength).CopyTo(response.AsSpan(12, questionLength));

        int answerOffset = 12 + questionLength;
        response[answerOffset] = 0xC0;
        response[answerOffset + 1] = 0x0C;
        WriteUInt16BigEndian(response, answerOffset + 2, DnsTypeA);
        WriteUInt16BigEndian(response, answerOffset + 4, DnsClassIn);
        WriteUInt32BigEndian(response, answerOffset + 6, 3);
        WriteUInt16BigEndian(response, answerOffset + 10, 4);
        answerAddress.GetAddressBytes().CopyTo(response, answerOffset + 12);
        return true;
    }

    private static int RunQuery(string serverText, string qname, string expectedText, int count)
    {
        IPAddress serverAddress = IPAddress.Parse(serverText);
        IPAddress expectedAddress = IPAddress.Parse(expectedText);
        if (!IPAddress.IsLoopback(serverAddress) || expectedAddress.AddressFamily != AddressFamily.InterNetwork ||
            count is < 1 or > 10 || !qname.EndsWith(".invalid", StringComparison.OrdinalIgnoreCase))
        {
            throw new ArgumentException("The query probe accepts only a loopback DNS server, an .invalid name, and a small repeat count.");
        }

        string sid = WindowsIdentity.GetCurrent().User?.Value ?? throw new InvalidOperationException("No Windows SID is available.");
        var answers = new List<string>(count);
        for (int i = 0; i < count; i++)
        {
            answers.Add(QueryA(serverAddress, qname));
        }

        if (answers.Any(answer => !IPAddress.TryParse(answer, out IPAddress? parsed) || !parsed.Equals(expectedAddress)))
        {
            throw new InvalidDataException("The Windows DNS API returned an unexpected sentinel answer.");
        }

        Console.WriteLine($"NDM_USER_SID={sid}");
        Console.WriteLine($"NDM_DNSCLIENT_PROOF=server={serverAddress};name={qname};answers={string.Join(',', answers)}");
        return 0;
    }

    private static string QueryA(IPAddress serverAddress, string qname)
    {
        IntPtr queryName = IntPtr.Zero;
        IntPtr serverList = IntPtr.Zero;
        IntPtr records = IntPtr.Zero;
        try
        {
            queryName = Marshal.StringToHGlobalUni(qname);
            serverList = AllocateDnsServerList(serverAddress);
            var request = new DnsQueryRequest
            {
                Version = 1,
                QueryName = queryName,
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
            {
                throw new DnsApiStatusException(status, result.QueryStatus);
            }

            for (IntPtr record = records; record != IntPtr.Zero; record = Marshal.ReadIntPtr(record))
            {
                if (Marshal.ReadInt16(record, DnsRecordTypeOffset) != DnsTypeA)
                {
                    continue;
                }

                byte[] bytes = new byte[4];
                Marshal.Copy(IntPtr.Add(record, DnsRecordDataOffset), bytes, 0, bytes.Length);
                return new IPAddress(bytes).ToString();
            }

            throw new InvalidDataException("DnsQueryEx returned no A record.");
        }
        finally
        {
            if (records != IntPtr.Zero) DnsFree(records, DnsFreeRecordList);
            if (serverList != IntPtr.Zero) Marshal.FreeHGlobal(serverList);
            if (queryName != IntPtr.Zero) Marshal.FreeHGlobal(queryName);
        }
    }

    private static IntPtr AllocateDnsServerList(IPAddress address)
    {
        IntPtr memory = Marshal.AllocHGlobal(DnsAddrArrayHeaderSize + DnsAddrSize);
        for (int offset = 0; offset < DnsAddrArrayHeaderSize + DnsAddrSize; offset += sizeof(int))
        {
            Marshal.WriteInt32(memory, offset, 0);
        }

        Marshal.WriteInt32(memory, 0, 1); // MaxCount is the number of DNS_ADDR entries.
        Marshal.WriteInt32(memory, 4, 1); // AddrCount
        Marshal.WriteInt16(memory, 12, (short)AddressFamily.InterNetwork);
        int sockaddr = DnsAddrArrayHeaderSize;
        Marshal.WriteInt16(memory, sockaddr, (short)AddressFamily.InterNetwork);
        Marshal.WriteInt16(memory, sockaddr + 2, unchecked((short)IPAddress.HostToNetworkOrder((short)53)));
        byte[] addressBytes = address.GetAddressBytes();
        for (int i = 0; i < addressBytes.Length; i++) Marshal.WriteByte(memory, sockaddr + 4 + i, addressBytes[i]);
        return memory;
    }

    private static ushort ReadUInt16BigEndian(byte[] data, int offset) =>
        (ushort)((data[offset] << 8) | data[offset + 1]);

    private static void WriteUInt16BigEndian(byte[] data, int offset, int value)
    {
        data[offset] = (byte)(value >> 8);
        data[offset + 1] = (byte)value;
    }

    private static void WriteUInt32BigEndian(byte[] data, int offset, uint value)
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

    private sealed class DnsApiStatusException(int dnsStatus, int queryStatus) : Exception
    {
        public int DnsStatus { get; } = dnsStatus;
        public int QueryStatus { get; } = queryStatus;
    }

    [DllImport("dnsapi.dll", ExactSpelling = true)]
    private static extern int DnsQueryEx(ref DnsQueryRequest queryRequest, ref DnsQueryResult queryResults, IntPtr cancelHandle);

    [DllImport("dnsapi.dll", ExactSpelling = true)]
    private static extern void DnsFree(IntPtr data, int freeType);
}
