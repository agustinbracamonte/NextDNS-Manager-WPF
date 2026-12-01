using System.Xml;
using System.Xml.Linq;

namespace WfpDnsObserver.Core;

public enum NetshFailureReason
{
    Unknown,
    EventCollectionDisabled,
    AccessDenied,
    NoMatchingEvents,
    InvalidCommand
}

public enum NetshOutputState
{
    Missing,
    Empty,
    EmptyXml,
    XmlWithEvents,
    InvalidXml
}

public sealed record NetshFailureDiagnosis(
    NetshFailureReason Reason,
    NetshOutputState OutputState,
    int StandardOutputCharacters,
    int StandardErrorCharacters)
{
    public bool IsInconclusive =>
        Reason is NetshFailureReason.EventCollectionDisabled or
            NetshFailureReason.AccessDenied or
            NetshFailureReason.NoMatchingEvents ||
        OutputState == NetshOutputState.EmptyXml;

    public string ToSanitizedText() =>
        $"diagnostic={Reason.ToString().ToLowerInvariant()} output={OutputState.ToString().ToLowerInvariant()} stdout_chars={StandardOutputCharacters} stderr_chars={StandardErrorCharacters}";
}

/// <summary>
/// Classifies netsh failure signals without returning or logging their raw text or XML.
/// </summary>
public static class NetshFailureSanitizer
{
    public static NetshFailureDiagnosis Classify(string standardOutput, string standardError, string? outputFileContent)
    {
        ArgumentNullException.ThrowIfNull(standardOutput);
        ArgumentNullException.ThrowIfNull(standardError);

        NetshOutputState outputState = ClassifyOutput(outputFileContent);
        string messageText = standardOutput + "\n" + standardError;
        NetshFailureReason reason;

        if (ContainsAny(messageText, "0x80320013", "network event collection is disabled", "network events are disabled"))
            reason = NetshFailureReason.EventCollectionDisabled;
        else if (ContainsAny(messageText, "access is denied", "access denied"))
            reason = NetshFailureReason.AccessDenied;
        else if (ContainsAny(messageText, "no matching events", "no matching network events", "no events found", "no events to display") ||
                 outputState == NetshOutputState.EmptyXml)
            reason = NetshFailureReason.NoMatchingEvents;
        else if (ContainsAny(messageText, "invalid parameter", "invalid command", "unrecognized command", "syntax error"))
            reason = NetshFailureReason.InvalidCommand;
        else
            reason = NetshFailureReason.Unknown;

        return new NetshFailureDiagnosis(reason, outputState, standardOutput.Length, standardError.Length);
    }

    private static NetshOutputState ClassifyOutput(string? content)
    {
        if (content is null)
            return NetshOutputState.Missing;
        if (string.IsNullOrWhiteSpace(content))
            return NetshOutputState.Empty;

        var settings = new XmlReaderSettings
        {
            DtdProcessing = DtdProcessing.Prohibit,
            XmlResolver = null,
            IgnoreComments = true,
            IgnoreWhitespace = true
        };

        try
        {
            using var stringReader = new StringReader(content);
            using XmlReader reader = XmlReader.Create(stringReader, settings);
            XDocument document = XDocument.Load(reader, LoadOptions.None);
            return document.Descendants().Any(element => element.Name.LocalName == "netEvent")
                ? NetshOutputState.XmlWithEvents
                : NetshOutputState.EmptyXml;
        }
        catch (XmlException)
        {
            return NetshOutputState.InvalidXml;
        }
    }

    private static bool ContainsAny(string value, params string[] phrases) =>
        phrases.Any(phrase => value.Contains(phrase, StringComparison.OrdinalIgnoreCase));
}
