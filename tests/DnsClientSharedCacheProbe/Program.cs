using System.Net;
using System.Net.Sockets;
using System.Security.Principal;
using System.Text;

namespace DnsClientSharedCacheProbe;

internal static class Program
{
    private const ushort DnsTypeA = 1;
    private const ushort DnsTypeAaaa = 28;
    private const ushort DnsClassIn = 1;
    private static readonly IPAddress FirstIpv4Answer = IPAddress.Parse("192.0.2.11");
    private static readonly IPAddress SecondIpv4Answer = IPAddress.Parse("192.0.2.22");
    private static readonly IPAddress FirstIpv6Answer = IPAddress.Parse("2001:db8::11");
    private static readonly IPAddress SecondIpv6Answer = IPAddress.Parse("2001:db8::22");

    private static int Main(string[] args)
    {
        try
        {
            if (args.Length == 6 && args[0] == "--server")
            {
                return RunServer(args[1], args[2], args[3], args[4], args[5]);
            }

            if (args.Length == 3 && args[0] == "--query")
            {
                return RunQuery(args[1], args[2]);
            }

            Console.Error.WriteLine("DNS-CACHE-PROBE-FAIL category=invalid_arguments");
            return 2;
        }
        catch (Exception exception)
        {
            string category = exception switch
            {
                SocketException addressInUseException when addressInUseException.SocketErrorCode == SocketError.AddressAlreadyInUse => "udp53_address_in_use",
                SocketException accessDeniedException when accessDeniedException.SocketErrorCode == SocketError.AccessDenied => "udp53_access_denied",
                SocketException => "socket",
                UnauthorizedAccessException => "access_denied",
                InvalidDataException => "invalid_dns_reply",
                ArgumentException => "invalid_argument",
                IOException => "io",
                _ => "unexpected"
            };
            Console.Error.WriteLine($"DNS-CACHE-PROBE-FAIL category={category}");
            return 1;
        }
    }

    private static int RunServer(string expectedName, string switchFile, string readyFile, string stopFile, string logFile)
    {
        string normalizedExpectedName = NormalizeDnsName(expectedName);
        if (!normalizedExpectedName.EndsWith(".invalid", StringComparison.OrdinalIgnoreCase))
        {
            throw new ArgumentException("The probe accepts only a reserved .invalid name.");
        }

        using var server = new UdpClient(AddressFamily.InterNetwork);
        server.ExclusiveAddressUse = true;
        server.Client.Bind(new IPEndPoint(IPAddress.Loopback, 53));
        server.Client.ReceiveTimeout = 250;
        Directory.CreateDirectory(Path.GetDirectoryName(readyFile)!);
        File.WriteAllText(readyFile, "ready", Encoding.ASCII);

        while (!File.Exists(stopFile))
        {
            try
            {
                IPEndPoint source = new(IPAddress.Any, 0);
                byte[] request = server.Receive(ref source);
                bool switched = File.Exists(switchFile);
                if (!TryCreateResponse(request, normalizedExpectedName, switched, out byte[] response, out ushort queryType, out string qname))
                {
                    continue;
                }

                string phase = switched ? "after" : "before";
                string type = queryType == DnsTypeA ? "A" : "AAAA";
                File.AppendAllText(logFile, $"{phase};{type}{Environment.NewLine}", Encoding.ASCII);
                // Persist the observation before answering so the client cannot
                // finish before the runner can verify that this query reached us.
                server.Send(response, response.Length, source);
            }
            catch (SocketException exception) when (exception.SocketErrorCode is SocketError.TimedOut or SocketError.WouldBlock)
            {
                // Poll the stop marker without changing any host networking state.
            }
        }

        return 0;
    }

    private static bool TryCreateResponse(
        byte[] request,
        string expectedName,
        bool switched,
        out byte[] response,
        out ushort queryType,
        out string qname)
    {
        response = [];
        queryType = 0;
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
            if (length == 0)
            {
                break;
            }
            if ((length & 0xC0) != 0 || length > 63 || cursor + length > request.Length)
            {
                return false;
            }
            labels.Add(Encoding.ASCII.GetString(request, cursor, length));
            cursor += length;
        }

        if (cursor + 4 > request.Length)
        {
            return false;
        }

        qname = string.Join('.', labels).ToLowerInvariant();
        queryType = ReadUInt16BigEndian(request, cursor);
        ushort queryClass = ReadUInt16BigEndian(request, cursor + 2);
        if (!string.Equals(qname, expectedName, StringComparison.OrdinalIgnoreCase) ||
            queryClass != DnsClassIn || queryType is not (DnsTypeA or DnsTypeAaaa))
        {
            return false;
        }

        IPAddress answerAddress = queryType switch
        {
            DnsTypeA when switched => SecondIpv4Answer,
            DnsTypeA => FirstIpv4Answer,
            DnsTypeAaaa when switched => SecondIpv6Answer,
            _ => FirstIpv6Answer
        };

        int questionLength = cursor + 4 - 12;
        byte[] addressBytes = answerAddress.GetAddressBytes();
        response = new byte[12 + questionLength + 12 + addressBytes.Length];
        request.AsSpan(0, 2).CopyTo(response.AsSpan(0, 2));
        ushort queryFlags = ReadUInt16BigEndian(request, 2);
        WriteUInt16BigEndian(response, 2, (ushort)(0x8480 | (queryFlags & 0x0100)));
        WriteUInt16BigEndian(response, 4, 1);
        WriteUInt16BigEndian(response, 6, 1);
        request.AsSpan(12, questionLength).CopyTo(response.AsSpan(12, questionLength));

        int answerOffset = 12 + questionLength;
        response[answerOffset] = 0xC0;
        response[answerOffset + 1] = 0x0C;
        WriteUInt16BigEndian(response, answerOffset + 2, queryType);
        WriteUInt16BigEndian(response, answerOffset + 4, DnsClassIn);
        WriteUInt32BigEndian(response, answerOffset + 6, 300);
        WriteUInt16BigEndian(response, answerOffset + 10, (ushort)addressBytes.Length);
        addressBytes.CopyTo(response, answerOffset + 12);
        return true;
    }

    private static int RunQuery(string name, string expectedSid)
    {
        string qname = NormalizeDnsName(name);
        if (!qname.EndsWith(".invalid", StringComparison.OrdinalIgnoreCase))
        {
            throw new ArgumentException("The probe accepts only a reserved .invalid name.");
        }

        string currentSid = WindowsIdentity.GetCurrent().User?.Value ?? throw new InvalidOperationException();
        if (!string.Equals(currentSid, expectedSid, StringComparison.OrdinalIgnoreCase))
        {
            throw new InvalidOperationException("The query process identity did not match the temporary account.");
        }

        // A trailing dot keeps the operating-system resolver from appending a search suffix.
        IPAddress[] answers = Dns.GetHostAddresses(qname + ".");
        if (answers.Length == 0)
        {
            throw new InvalidDataException("The system resolver returned no addresses.");
        }

        Console.WriteLine("CACHE_PROBE_IDENTITY=ok");
        Console.WriteLine($"CACHE_PROBE_ANSWERS={string.Join(',', answers.Select(address => address.ToString()).OrderBy(value => value, StringComparer.Ordinal))}");
        return 0;
    }

    private static string NormalizeDnsName(string value) => value.Trim().TrimEnd('.').ToLowerInvariant();

    private static ushort ReadUInt16BigEndian(byte[] data, int offset) =>
        (ushort)((data[offset] << 8) | data[offset + 1]);

    private static void WriteUInt16BigEndian(byte[] data, int offset, ushort value)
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
}
