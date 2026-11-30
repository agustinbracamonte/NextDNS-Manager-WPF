using System.Net;
using System.Net.Http.Headers;
using System.Text;

namespace UserScopedDohProbe;

internal static class DohSelfTest
{
    private const string SyntheticProfile = "a1b2c3";
    private const string SyntheticDomain = "self-test.invalid";
    private const string SyntheticAddress = "192.0.2.42";

    public static async Task RunAsync()
    {
        using var client = new DohDnsClient(new SyntheticDohHandler());
        DnsQueryResult result = await client.QueryAsync(
            SyntheticProfile,
            SyntheticDomain,
            DnsQueryType.A,
            TimeSpan.FromSeconds(2)).ConfigureAwait(false);
        if (result.ResponseCodeName != "NOERROR" || result.Answers.Count != 1 ||
            result.Answers[0] != new DnsAnswer("A", SyntheticAddress))
            throw new InvalidDataException("Synthetic DoH assertion failed.");
    }

    private sealed class SyntheticDohHandler : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            if (request.Method != HttpMethod.Post || request.RequestUri?.Scheme != Uri.UriSchemeHttps ||
                request.RequestUri.Host != "dns.nextdns.io" || request.RequestUri.AbsolutePath != "/" + SyntheticProfile ||
                request.Content?.Headers.ContentType?.MediaType != "application/dns-message" ||
                !request.Headers.Accept.Any(value => value.MediaType == "application/dns-message"))
                throw new InvalidDataException("Synthetic DoH request assertion failed.");

            byte[] query = await request.Content.ReadAsByteArrayAsync(cancellationToken).ConfigureAwait(false);
            if (query.Length < 17) throw new InvalidDataException("Synthetic DNS query is incomplete.");

            using var response = new MemoryStream();
            response.Write(query, 0, 2); // Query identifier.
            WriteUInt16(response, 0x8180); // Response, recursion available, NOERROR.
            WriteUInt16(response, 1); // One question.
            WriteUInt16(response, 1); // One answer.
            WriteUInt16(response, 0);
            WriteUInt16(response, 0);
            response.Write(query, 12, query.Length - 12); // Echo question.
            response.WriteByte(0xC0);
            response.WriteByte(0x0C); // Compressed owner name.
            WriteUInt16(response, (ushort)DnsQueryType.A);
            WriteUInt16(response, 1); // IN.
            response.Write([0, 0, 0, 30]);
            WriteUInt16(response, 4);
            response.Write(IPAddress.Parse(SyntheticAddress).GetAddressBytes());

            var message = new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(response.ToArray())
            };
            message.Content.Headers.ContentType = new MediaTypeHeaderValue("application/dns-message");
            return message;
        }

        private static void WriteUInt16(Stream stream, ushort value)
        {
            stream.WriteByte((byte)(value >> 8));
            stream.WriteByte((byte)value);
        }
    }
}
