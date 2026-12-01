using System.Globalization;
using System.Text.RegularExpressions;
using System.Xml;
using System.Xml.Linq;

namespace WfpDnsObserver.Core;

public sealed record WfpUserAliasCount(string Alias, int Events);

public sealed record WfpDnsEventSnapshot(
    int TotalEvents,
    int UdpEvents,
    int TcpEvents,
    int AllowedEvents,
    int DroppedEvents,
    int OtherEvents,
    int EventsWithoutUser,
    IReadOnlyList<WfpUserAliasCount> Users)
{
    public string ToSanitizedText()
    {
        string status = TotalEvents == 0 ? "not-observed" : "events-observed";
        var lines = new List<string>
        {
            $"WFP-DNS-OBSERVATION status={status} events={TotalEvents} udp={UdpEvents} tcp={TcpEvents} allowed={AllowedEvents} dropped={DroppedEvents} other={OtherEvents} attributed_users={Users.Count} events_without_user={EventsWithoutUser}"
        };

        foreach (WfpUserAliasCount user in Users)
            lines.Add($"WFP-DNS-USER alias={user.Alias} events={user.Events}");

        return string.Join(Environment.NewLine, lines);
    }
}

/// <summary>
/// Converts the XML returned by `netsh wfp show netevents` into aggregate counts.
/// SIDs are used only as transient in-memory keys to assign per-run aliases.
/// No raw SID, application path, or DNS name is returned from this type.
/// </summary>
public static class WfpDnsEventSnapshotParser
{
    private const int DnsPort = 53;
    private const int TcpProtocol = 6;
    private const int UdpProtocol = 17;
    private static readonly Regex SidPattern = new(@"^S-\d-(?:\d+-)*\d+$", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

    public static WfpDnsEventSnapshot Parse(string xml)
    {
        ArgumentNullException.ThrowIfNull(xml);

        var settings = new XmlReaderSettings
        {
            DtdProcessing = DtdProcessing.Prohibit,
            XmlResolver = null,
            IgnoreComments = true,
            IgnoreWhitespace = true
        };

        using var stringReader = new StringReader(xml);
        using XmlReader reader = XmlReader.Create(stringReader, settings);
        XDocument document = XDocument.Load(reader, LoadOptions.None);

        int udp = 0;
        int tcp = 0;
        int allowed = 0;
        int dropped = 0;
        int other = 0;
        int withoutUser = 0;
        var aliasesBySid = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var eventsByAlias = new Dictionary<string, int>(StringComparer.Ordinal);

        foreach (XElement netEvent in document.Descendants().Where(element => element.Name.LocalName == "netEvent"))
        {
            XElement? header = netEvent.Elements().FirstOrDefault(element => element.Name.LocalName == "header");
            if (header is null || !TryReadInt(header, "remotePort", out int remotePort) || remotePort != DnsPort ||
                !TryReadInt(header, "ipProtocol", out int protocol) || protocol is not (TcpProtocol or UdpProtocol))
            {
                continue;
            }

            if (protocol == UdpProtocol)
                udp++;
            else
                tcp++;

            string eventType = ReadChildValue(netEvent, "type");
            if (eventType.Contains("CLASSIFY_ALLOW", StringComparison.OrdinalIgnoreCase))
                allowed++;
            else if (eventType.Contains("CLASSIFY_DROP", StringComparison.OrdinalIgnoreCase))
                dropped++;
            else
                other++;

            string sid = ReadChildValue(header, "userId");
            if (!SidPattern.IsMatch(sid))
            {
                withoutUser++;
                continue;
            }

            if (!aliasesBySid.TryGetValue(sid, out string? alias))
            {
                alias = $"User{aliasesBySid.Count + 1}";
                aliasesBySid.Add(sid, alias);
            }

            eventsByAlias[alias] = eventsByAlias.GetValueOrDefault(alias) + 1;
        }

        WfpUserAliasCount[] users = eventsByAlias
            .Select(pair => new WfpUserAliasCount(pair.Key, pair.Value))
            .OrderBy(user => user.Alias, StringComparer.Ordinal)
            .ToArray();

        return new WfpDnsEventSnapshot(
            udp + tcp,
            udp,
            tcp,
            allowed,
            dropped,
            other,
            withoutUser,
            users);
    }

    private static bool TryReadInt(XElement parent, string childName, out int value)
    {
        string text = ReadChildValue(parent, childName);
        return int.TryParse(text, NumberStyles.Integer, CultureInfo.InvariantCulture, out value);
    }

    private static string ReadChildValue(XElement parent, string childName) =>
        parent.Elements().FirstOrDefault(element => element.Name.LocalName == childName)?.Value.Trim() ?? string.Empty;
}
