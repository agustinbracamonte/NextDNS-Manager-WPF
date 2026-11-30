using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;

namespace UserScopedDohProbe;

internal enum DnsQueryType : ushort
{
    A = 1,
    AAAA = 28
}

internal sealed record DnsAnswer(string TypeName, string Value);

internal sealed record DnsQueryResult(string ResponseCodeName, IReadOnlyList<DnsAnswer> Answers);

internal static class DohQueryValidator
{
    public static bool IsValidProfile(string? profile) =>
        profile is { Length: 6 } && profile.All(Uri.IsHexDigit);

    public static bool TryNormalizeDomain(string? domain, out string normalized)
    {
        normalized = string.Empty;
        if (string.IsNullOrWhiteSpace(domain) || domain.Contains('/') || domain.Contains(':') ||
            domain.Contains('?') || domain.Contains('#') || domain.Contains('@'))
            return false;

        string input = domain.Trim().TrimEnd('.');
        if (input.Length == 0) return false;

        try
        {
            string ascii = new IdnMapping().GetAscii(input).ToLowerInvariant();
            if (ascii.Length > 253) return false;
            string[] labels = ascii.Split('.');
            if (labels.Any(label => label.Length is 0 or > 63 ||
                                    label[0] == '-' || label[^1] == '-' ||
                                    label.Any(character => !(character is >= 'a' and <= 'z' or >= '0' and <= '9' or '-'))))
                return false;

            normalized = ascii;
            return true;
        }
        catch (ArgumentException)
        {
            return false;
        }
    }
}

internal sealed class DohDnsClient : IDisposable
{
    private static readonly Uri EndpointBase = new("https://dns.nextdns.io/");
    private const int MaximumDnsMessageLength = ushort.MaxValue;
    private readonly HttpClient _httpClient;

    public DohDnsClient(HttpMessageHandler? handler = null)
    {
        _httpClient = handler is null
            ? new HttpClient(new HttpClientHandler { AllowAutoRedirect = false })
            : new HttpClient(handler, disposeHandler: true);
    }

    public async Task<DnsQueryResult> QueryAsync(
        string profile,
        string domain,
        DnsQueryType type,
        TimeSpan timeout,
        CancellationToken cancellationToken = default)
    {
        if (!DohQueryValidator.IsValidProfile(profile))
            throw new ArgumentException("Invalid profile.", nameof(profile));
        if (!DohQueryValidator.TryNormalizeDomain(domain, out string normalizedDomain))
            throw new ArgumentException("Invalid DNS name.", nameof(domain));
        if (!Enum.IsDefined(type))
            throw new ArgumentOutOfRangeException(nameof(type));
        if (timeout <= TimeSpan.Zero || timeout > TimeSpan.FromSeconds(30))
            throw new ArgumentOutOfRangeException(nameof(timeout));

        using var timeoutSource = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeoutSource.CancelAfter(timeout);
        byte[] query = DnsWireProtocol.CreateQuery(normalizedDomain, type, out ushort queryId);
        var requestUri = new Uri(EndpointBase, Uri.EscapeDataString(profile));
        using var request = new HttpRequestMessage(HttpMethod.Post, requestUri);
        request.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/dns-message"));
        request.Content = new ByteArrayContent(query);
        request.Content.Headers.ContentType = new MediaTypeHeaderValue("application/dns-message");

        using HttpResponseMessage response = await _httpClient.SendAsync(
            request,
            HttpCompletionOption.ResponseHeadersRead,
            timeoutSource.Token).ConfigureAwait(false);
        response.EnsureSuccessStatusCode();
        if (!string.Equals(response.Content.Headers.ContentType?.MediaType,
                "application/dns-message", StringComparison.OrdinalIgnoreCase))
            throw new InvalidDataException();

        byte[] body = await ReadBoundedAsync(response.Content, timeoutSource.Token).ConfigureAwait(false);
        return DnsWireProtocol.ParseResponse(body, queryId, normalizedDomain, type);
    }

    public void Dispose() => _httpClient.Dispose();

    private static async Task<byte[]> ReadBoundedAsync(HttpContent content, CancellationToken cancellationToken)
    {
        if (content.Headers.ContentLength is > MaximumDnsMessageLength)
            throw new InvalidDataException();

        await using Stream stream = await content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
        using var buffer = new MemoryStream();
        byte[] chunk = new byte[4096];
        while (true)
        {
            int count = await stream.ReadAsync(chunk, cancellationToken).ConfigureAwait(false);
            if (count == 0) break;
            if (buffer.Length + count > MaximumDnsMessageLength)
                throw new InvalidDataException();
            buffer.Write(chunk, 0, count);
        }
        return buffer.ToArray();
    }
}

internal static class DnsWireProtocol
{
    private const ushort InternetClass = 1;
    private const ushort QueryResponseFlag = 0x8000;
    private const ushort TruncatedFlag = 0x0200;

    public static byte[] CreateQuery(string domain, DnsQueryType type, out ushort queryId)
    {
        Span<byte> randomId = stackalloc byte[2];
        RandomNumberGenerator.Fill(randomId);
        queryId = (ushort)((randomId[0] << 8) | randomId[1]);

        using var message = new MemoryStream();
        WriteUInt16(message, queryId);
        WriteUInt16(message, 0x0100); // Recursion desired.
        WriteUInt16(message, 1); // One question.
        WriteUInt16(message, 0);
        WriteUInt16(message, 0);
        WriteUInt16(message, 0);

        foreach (string label in domain.Split('.'))
        {
            byte[] labelBytes = Encoding.ASCII.GetBytes(label);
            message.WriteByte((byte)labelBytes.Length);
            message.Write(labelBytes);
        }
        message.WriteByte(0);
        WriteUInt16(message, (ushort)type);
        WriteUInt16(message, InternetClass);
        return message.ToArray();
    }

    public static DnsQueryResult ParseResponse(byte[] message, ushort expectedId, string expectedDomain, DnsQueryType expectedType)
    {
        if (message.Length < 12) throw new InvalidDataException();
        ushort id = ReadUInt16(message, 0);
        ushort flags = ReadUInt16(message, 2);
        ushort questionCount = ReadUInt16(message, 4);
        ushort answerCount = ReadUInt16(message, 6);
        if (id != expectedId || (flags & QueryResponseFlag) == 0 || questionCount != 1 ||
            (flags & 0x7800) != 0 || (flags & TruncatedFlag) != 0)
            throw new InvalidDataException();

        int offset = 12;
        string questionName = ReadName(message, ref offset);
        EnsureAvailable(message, offset, 4);
        ushort questionType = ReadUInt16(message, offset);
        ushort questionClass = ReadUInt16(message, offset + 2);
        offset += 4;
        if (!string.Equals(questionName, expectedDomain, StringComparison.OrdinalIgnoreCase) ||
            questionType != (ushort)expectedType || questionClass != InternetClass)
            throw new InvalidDataException();

        var answers = new List<DnsAnswer>(answerCount);
        for (int i = 0; i < answerCount; i++)
        {
            _ = ReadName(message, ref offset);
            EnsureAvailable(message, offset, 10);
            ushort type = ReadUInt16(message, offset);
            ushort recordClass = ReadUInt16(message, offset + 2);
            ushort dataLength = ReadUInt16(message, offset + 8);
            offset += 10;
            EnsureAvailable(message, offset, dataLength);

            if (recordClass == InternetClass && type is (ushort)DnsQueryType.A or (ushort)DnsQueryType.AAAA)
            {
                int expectedLength = type == (ushort)DnsQueryType.A ? 4 : 16;
                if (dataLength != expectedLength) throw new InvalidDataException();
                var address = new IPAddress(message.AsSpan(offset, dataLength));
                answers.Add(new DnsAnswer(type == (ushort)DnsQueryType.A ? "A" : "AAAA", address.ToString()));
            }
            offset += dataLength;
        }

        int responseCode = flags & 0x000F;
        return new DnsQueryResult(GetResponseCodeName(responseCode), answers);
    }

    private static string ReadName(byte[] message, ref int offset)
    {
        var labels = new List<string>();
        int cursor = offset;
        int consumedOffset = -1;
        var visited = new HashSet<int>();
        while (true)
        {
            EnsureAvailable(message, cursor, 1);
            byte length = message[cursor++];
            if (length == 0)
            {
                if (consumedOffset < 0) offset = cursor;
                else offset = consumedOffset;
                return string.Join('.', labels);
            }

            if ((length & 0xC0) == 0xC0)
            {
                EnsureAvailable(message, cursor, 1);
                int pointer = ((length & 0x3F) << 8) | message[cursor++];
                if (pointer >= message.Length || !visited.Add(pointer)) throw new InvalidDataException();
                if (consumedOffset < 0) consumedOffset = cursor;
                cursor = pointer;
                continue;
            }

            if ((length & 0xC0) != 0) throw new InvalidDataException();
            EnsureAvailable(message, cursor, length);
            string label = Encoding.ASCII.GetString(message, cursor, length);
            if (label.Any(character => character is < '!' or > '~')) throw new InvalidDataException();
            labels.Add(label);
            cursor += length;
            if (labels.Sum(value => value.Length + 1) > 254) throw new InvalidDataException();
        }
    }

    private static string GetResponseCodeName(int responseCode) => responseCode switch
    {
        0 => "NOERROR",
        1 => "FORMERR",
        2 => "SERVFAIL",
        3 => "NXDOMAIN",
        4 => "NOTIMP",
        5 => "REFUSED",
        _ => responseCode.ToString(CultureInfo.InvariantCulture)
    };

    private static void EnsureAvailable(byte[] message, int offset, int length)
    {
        if (offset < 0 || length < 0 || offset > message.Length - length)
            throw new InvalidDataException();
    }

    private static ushort ReadUInt16(byte[] message, int offset)
    {
        EnsureAvailable(message, offset, 2);
        return (ushort)((message[offset] << 8) | message[offset + 1]);
    }

    private static void WriteUInt16(Stream stream, ushort value)
    {
        stream.WriteByte((byte)(value >> 8));
        stream.WriteByte((byte)value);
    }
}
