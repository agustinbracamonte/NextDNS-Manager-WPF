using System.Net;
using System.Net.Http.Headers;
using System.Text;
using UserScopedDohProbe;

internal static class Program
{
    private static int _assertions;

    private static async Task<int> Main()
    {
        try
        {
            TestValidation();
            await DohSelfTest.RunAsync();
            Check(true, "The standalone self-test uses the synthetic transport successfully.");
            await TestSimulatedDohQueryAsync();
            await TestSimulatedTimeoutAsync();
            Console.WriteLine($"PASS: {_assertions} UserScopedDohProbe assertions (simulated transport only).");
            return 0;
        }
        catch (Exception exception)
        {
            Console.Error.WriteLine("FAIL: " + exception.Message);
            return 1;
        }
    }

    private static void TestValidation()
    {
        Check(DohQueryValidator.IsValidProfile("a1B2c3"), "A six-character hexadecimal profile is accepted.");
        Check(!DohQueryValidator.IsValidProfile("secret"), "A non-hexadecimal profile is rejected.");
        Check(!DohQueryValidator.IsValidProfile("abc1234"), "A profile with the wrong length is rejected.");
        Check(DohQueryValidator.TryNormalizeDomain(" BÜCHER.de. ", out string unicodeDomain) && unicodeDomain == "xn--bcher-kva.de",
            "Unicode DNS names are normalized to IDNA ASCII.");
        Check(!DohQueryValidator.TryNormalizeDomain("https://example.com/path", out _), "URLs are rejected as DNS names.");
        Check(!DohQueryValidator.TryNormalizeDomain("bad..example", out _), "Empty DNS labels are rejected.");
    }

    private static async Task TestSimulatedDohQueryAsync()
    {
        var handler = new SimulatedHandler(request =>
        {
            Uri? requestUri = request.RequestUri;
            Check(request.Method == HttpMethod.Post, "DoH uses an HTTP POST request.");
            Check(requestUri is not null && requestUri.Scheme == Uri.UriSchemeHttps && requestUri.Host == "dns.nextdns.io",
                "The request uses the fixed HTTPS DoH origin.");
            Check(requestUri?.AbsolutePath == "/a1b2c3", "The selected profile is present only in the request path.");
            Check(request.Headers.Accept.Any(value => value.MediaType == "application/dns-message"),
                "The request accepts DNS wire-format responses.");
            Check(request.Content?.Headers.ContentType?.MediaType == "application/dns-message",
                "The request body uses the DNS wire-format media type.");

            byte[] query = request.Content!.ReadAsByteArrayAsync().GetAwaiter().GetResult();
            ushort queryId = (ushort)((query[0] << 8) | query[1]);
            byte[] response = BuildAResponse(queryId, "example.com", "192.0.2.42");
            var message = new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(response)
            };
            message.Content.Headers.ContentType = new MediaTypeHeaderValue("application/dns-message");
            return message;
        });

        using var client = new DohDnsClient(handler);
        DnsQueryResult result = await client.QueryAsync("a1b2c3", "example.com", DnsQueryType.A, TimeSpan.FromSeconds(2));
        Check(result.ResponseCodeName == "NOERROR", "The DNS RCODE is decoded.");
        Check(result.Answers.Count == 1 && result.Answers[0].Value == "192.0.2.42",
            "A simulated A answer is decoded correctly.");
        Check(handler.RequestCount == 1, "Exactly one query is sent for one invocation.");
    }

    private static async Task TestSimulatedTimeoutAsync()
    {
        var handler = new TimeoutHandler();
        using var client = new DohDnsClient(handler);
        using var cancellation = new CancellationTokenSource(TimeSpan.FromMilliseconds(80));
        try
        {
            await client.QueryAsync("a1b2c3", "example.com", DnsQueryType.A, TimeSpan.FromSeconds(2), cancellation.Token);
            throw new InvalidOperationException("Assertion failed: a simulated cancellation should time out.");
        }
        catch (OperationCanceledException)
        {
            Check(handler.RequestCount == 1, "A canceled simulated request is interrupted.");
        }
    }

    private static byte[] BuildAResponse(ushort queryId, string domain, string address)
    {
        using var response = new MemoryStream();
        WriteUInt16(response, queryId);
        WriteUInt16(response, 0x8180); // Response, recursion available, NOERROR.
        WriteUInt16(response, 1);
        WriteUInt16(response, 1);
        WriteUInt16(response, 0);
        WriteUInt16(response, 0);
        WriteName(response, domain);
        WriteUInt16(response, 1);
        WriteUInt16(response, 1);
        response.WriteByte(0xC0);
        response.WriteByte(0x0C);
        WriteUInt16(response, 1);
        WriteUInt16(response, 1);
        response.Write([0, 0, 0, 30]);
        WriteUInt16(response, 4);
        response.Write(IPAddress.Parse(address).GetAddressBytes());
        return response.ToArray();
    }

    private static void WriteName(Stream stream, string domain)
    {
        foreach (string label in domain.Split('.'))
        {
            byte[] bytes = Encoding.ASCII.GetBytes(label);
            stream.WriteByte((byte)bytes.Length);
            stream.Write(bytes);
        }
        stream.WriteByte(0);
    }

    private static void WriteUInt16(Stream stream, ushort value)
    {
        stream.WriteByte((byte)(value >> 8));
        stream.WriteByte((byte)value);
    }

    private static void Check(bool condition, string description)
    {
        if (!condition) throw new InvalidOperationException("Assertion failed: " + description);
        _assertions++;
    }

    private sealed class SimulatedHandler(Func<HttpRequestMessage, HttpResponseMessage> respond) : HttpMessageHandler
    {
        public int RequestCount { get; private set; }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            RequestCount++;
            await Task.Yield();
            return respond(request);
        }
    }

    private sealed class TimeoutHandler : HttpMessageHandler
    {
        public int RequestCount { get; private set; }

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            RequestCount++;
            await Task.Delay(Timeout.InfiniteTimeSpan, cancellationToken);
            throw new InvalidOperationException("A canceled request must not return a response.");
        }
    }
}
