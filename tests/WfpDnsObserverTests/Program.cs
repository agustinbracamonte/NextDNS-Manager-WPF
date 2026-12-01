using WfpDnsObserver.Core;

namespace WfpDnsObserverTests;

internal static class Program
{
    private static int Main()
    {
        try
        {
            ParserCountsAndRedactsEventMetadata();
            ParserTreatsMissingAttributionAsUnknown();
            ParserRejectsExternalEntities();
            CollectionStateIsClassifiedWithoutGuessing();
            NetshFailuresAreSanitizedAndClassified();
            Console.WriteLine("WFP-DNS-OBSERVER-TESTS-OK");
            return 0;
        }
        catch
        {
            Console.Error.WriteLine("WFP-DNS-OBSERVER-TESTS-FAIL");
            return 1;
        }
    }

    private static void ParserCountsAndRedactsEventMetadata()
    {
        const string sidA = "S-1-5-21-101-202-303-1001";
        const string sidB = "S-1-5-21-101-202-303-1002";
        const string xml = """
            <wfpEvents>
              <item><netEvent><header><ipProtocol>17</ipProtocol><localPort>53001</localPort><remotePort>53</remotePort><appId>C:\Users\Alice\secret.exe</appId><userId>S-1-5-21-101-202-303-1001</userId></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_DROP</type></netEvent></item>
              <item><netEvent><header><ipProtocol>17</ipProtocol><localPort>53002</localPort><remotePort>53</remotePort><userId>S-1-5-21-101-202-303-1002</userId></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_ALLOW</type></netEvent></item>
              <item><netEvent><header><ipProtocol>6</ipProtocol><localPort>53003</localPort><remotePort>53</remotePort><userId>S-1-5-21-101-202-303-1001</userId></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_DROP</type></netEvent></item>
              <item><netEvent><header><ipProtocol>17</ipProtocol><localPort>53004</localPort><remotePort>443</remotePort><userId>S-1-5-18</userId></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_ALLOW</type></netEvent></item>
              <item><netEvent><header><ipProtocol>1</ipProtocol><localPort>53005</localPort><remotePort>53</remotePort><userId>S-1-5-18</userId></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_DROP</type></netEvent></item>
            </wfpEvents>
            """;

        WfpDnsEventSnapshot snapshot = WfpDnsEventSnapshotParser.Parse(xml);
        string output = snapshot.ToSanitizedText();
        Require(snapshot.TotalEvents == 3, "Only TCP/UDP events to remote port 53 should count.");
        Require(snapshot.UdpEvents == 2 && snapshot.TcpEvents == 1, "Protocol counts are incorrect.");
        Require(snapshot.AllowedEvents == 1 && snapshot.DroppedEvents == 2, "Classify result counts are incorrect.");
        Require(snapshot.Users.SequenceEqual([
            new WfpUserAliasCount("User1", 2),
            new WfpUserAliasCount("User2", 1)
        ]), "SID aliases or per-user counts are incorrect.");
        Require(!output.Contains(sidA, StringComparison.Ordinal) && !output.Contains(sidB, StringComparison.Ordinal), "Raw SIDs must not appear in output.");
        Require(!output.Contains("secret.exe", StringComparison.OrdinalIgnoreCase), "Application paths must not appear in output.");
        Require(!output.Contains("53001", StringComparison.Ordinal), "Port details must not appear in output.");
    }

    private static void ParserTreatsMissingAttributionAsUnknown()
    {
        const string xml = """
            <wfpEvents>
              <item><netEvent><header><ipProtocol>17</ipProtocol><remotePort>53</remotePort><userId/></header><type>FWPM_NET_EVENT_TYPE_CLASSIFY_DROP</type></netEvent></item>
              <item><netEvent><header><ipProtocol>6</ipProtocol><remotePort>53</remotePort><userId>not-a-sid</userId></header><type>FWPM_NET_EVENT_TYPE_PUBLIC_CLASSIFY_ALLOW</type></netEvent></item>
            </wfpEvents>
            """;

        WfpDnsEventSnapshot snapshot = WfpDnsEventSnapshotParser.Parse(xml);
        Require(snapshot.TotalEvents == 2 && snapshot.EventsWithoutUser == 2, "Missing or malformed SIDs must remain unattributed.");
        Require(snapshot.Users.Count == 0, "Unknown identity must not be assigned a user alias.");
        Require(snapshot.ToSanitizedText().Contains("status=events-observed", StringComparison.Ordinal), "Observed event status is missing.");
    }

    private static void ParserRejectsExternalEntities()
    {
        const string xml = "<!DOCTYPE x [<!ENTITY sid SYSTEM 'file:///C:/not-a-real-file'>]><wfpEvents>&sid;</wfpEvents>";
        try
        {
            _ = WfpDnsEventSnapshotParser.Parse(xml);
        }
        catch (System.Xml.XmlException)
        {
            return;
        }

        throw new InvalidOperationException("External entities must be rejected.");
    }

    private static void CollectionStateIsClassifiedWithoutGuessing()
    {
        Require(WfpNetEventCollectionStateDecoder.Decode(WfpNetEventCollectionStateDecoder.FwpUint32Type, 0) == WfpNetEventCollectionState.Disabled,
            "A confirmed zero collection option should be classified as disabled.");
        Require(WfpNetEventCollectionStateDecoder.Decode(WfpNetEventCollectionStateDecoder.FwpUint32Type, 1) == WfpNetEventCollectionState.Enabled,
            "A confirmed one collection option should be classified as enabled.");
        Require(WfpNetEventCollectionStateDecoder.Decode(WfpNetEventCollectionStateDecoder.FwpUint32Type, 2) == WfpNetEventCollectionState.Unknown,
            "Unexpected option values must not be classified.");
        Require(WfpNetEventCollectionStateDecoder.Decode(0, 0) == WfpNetEventCollectionState.Unknown,
            "Unexpected WFP data types must not be classified.");
    }

    private static void NetshFailuresAreSanitizedAndClassified()
    {
        NetshFailureDiagnosis disabled = NetshFailureSanitizer.Classify("FWP error 0x80320013", string.Empty, null);
        Require(disabled.Reason == NetshFailureReason.EventCollectionDisabled && disabled.IsInconclusive,
            "A documented disabled-events status should be inconclusive.");

        NetshFailureDiagnosis denied = NetshFailureSanitizer.Classify(string.Empty, "Access is denied.", null);
        Require(denied.Reason == NetshFailureReason.AccessDenied && denied.IsInconclusive,
            "An access denial should be reported as an inconclusive environment result.");

        NetshFailureDiagnosis noEvents = NetshFailureSanitizer.Classify(string.Empty, string.Empty,
            "<wfpEvents><netEvents numItems=\"0\" /></wfpEvents>");
        Require(noEvents.Reason == NetshFailureReason.NoMatchingEvents && noEvents.IsInconclusive,
            "A valid empty XML result should be inconclusive.");

        NetshFailureDiagnosis invalidCommand = NetshFailureSanitizer.Classify("Invalid parameter.", string.Empty, null);
        Require(invalidCommand.Reason == NetshFailureReason.InvalidCommand && !invalidCommand.IsInconclusive,
            "An invalid command must remain an error.");

        const string privateSid = "S-1-5-21-111-222-333-1001";
        const string privatePath = "C:\\Users\\private\\browser.exe";
        NetshFailureDiagnosis unknown = NetshFailureSanitizer.Classify(privateSid + privatePath, string.Empty, "not xml");
        string sanitized = unknown.ToSanitizedText();
        Require(unknown.Reason == NetshFailureReason.Unknown && !unknown.IsInconclusive,
            "Unknown failures must remain errors.");
        Require(!sanitized.Contains(privateSid, StringComparison.Ordinal) && !sanitized.Contains(privatePath, StringComparison.Ordinal),
            "Sanitized diagnostics must not echo raw stream content.");
        Require(sanitized.Contains("stdout_chars=", StringComparison.Ordinal),
            "Sanitized diagnostics should retain stream lengths for troubleshooting.");
    }

    private static void Require(bool condition, string message)
    {
        if (!condition)
            throw new InvalidOperationException(message);
    }
}
