using SessionSidFilteringPolicy;

internal static class Program
{
    private static int _assertions;

    private static int Main()
    {
        try
        {
            TestPerUserProcessRoutesBySessionAndSid();
            TestUnknownAndUntrustedIdentityFailClosed();
            TestDnscacheRequiresTrustedRequesterAttribution();
            TestInvalidAndAmbiguousBindingsFailClosed();
            Console.WriteLine($"PASS: {_assertions} synthetic session/SID policy assertions.");
            return 0;
        }
        catch (Exception exception)
        {
            Console.Error.WriteLine("FAIL: " + exception.Message);
            return 1;
        }
    }

    private static void TestPerUserProcessRoutesBySessionAndSid()
    {
        var bindings = new[]
        {
            new SessionProfileBinding("S-1-5-21-100-200-300-1001", 4, "A1B2C3"),
            new SessionProfileBinding("S-1-5-21-100-200-300-1001", 9, "D4E5F6"),
            new SessionProfileBinding("S-1-5-21-100-200-300-1002", 4, "112233")
        };

        DnsPolicyDecision userAConsole = DnsSessionPolicy.Evaluate(
            ProcessFlow("S-1-5-21-100-200-300-1001", 4),
            Snapshot(bindings, 4, "S-1-5-21-100-200-300-1001"));
        DnsPolicyDecision userARdp = DnsSessionPolicy.Evaluate(
            ProcessFlow("S-1-5-21-100-200-300-1001", 9),
            Snapshot(bindings, 9, "S-1-5-21-100-200-300-1001"));
        DnsPolicyDecision userBConsole = DnsSessionPolicy.Evaluate(
            ProcessFlow("S-1-5-21-100-200-300-1002", 4),
            Snapshot(bindings, 4, "S-1-5-21-100-200-300-1002"));

        CheckRoute(userAConsole, "a1b2c3", "Same SID in session 4 routes to its profile.");
        CheckRoute(userARdp, "d4e5f6", "The same SID in session 9 has an independent assignment.");
        CheckRoute(userBConsole, "112233", "A different SID in session 4 routes to its own profile.");

        DnsPolicyDecision outsideSelectedSession = DnsSessionPolicy.Evaluate(
            ProcessFlow("S-1-5-21-100-200-300-1001", 9),
            Snapshot(bindings, 4, "S-1-5-21-100-200-300-1001"));
        CheckNoRedirect(outsideSelectedSession, DnsPolicyReason.OutsideSelection,
            "A known identity outside the selected session is left untouched, even when it has a separate binding.");
        DnsPolicyDecision differentAccount = DnsSessionPolicy.Evaluate(
            ProcessFlow("S-1-5-21-100-200-300-1002", 4),
            Snapshot(bindings, 4, "S-1-5-21-100-200-300-1001"));
        CheckNoRedirect(differentAccount, DnsPolicyReason.OutsideSelection,
            "A different account in the selected session is left untouched.");
    }

    private static void TestUnknownAndUntrustedIdentityFailClosed()
    {
        SessionProfileBinding[] bindings = [new("S-1-5-21-1-2-3-1001", 4, "a1b2c3")];
        DnsSessionPolicySnapshot policy = Snapshot(bindings);

        CheckNoRedirect(DnsSessionPolicy.Evaluate(ProcessFlow(null, 4), policy), DnsPolicyReason.UnknownIdentity,
            "A missing SID is left untouched.");
        CheckNoRedirect(DnsSessionPolicy.Evaluate(ProcessFlow("S-1-5-21-1-2-3-1001", null), policy), DnsPolicyReason.UnknownIdentity,
            "A missing session ID is left untouched.");
        CheckNoRedirect(DnsSessionPolicy.Evaluate(ProcessFlow("not-a-sid", 4), policy), DnsPolicyReason.UnknownIdentity,
            "A malformed SID is left untouched.");
        CheckNoRedirect(DnsSessionPolicy.Evaluate(ProcessFlow("S-1-5-21-1-2-3-1001", 4, trusted: false), policy), DnsPolicyReason.UntrustedIdentity,
            "Untrusted process attribution is left untouched even when its values match a binding.");
        CheckNoRedirect(DnsSessionPolicy.Evaluate(null, policy), DnsPolicyReason.UnknownIdentity,
            "Missing flow metadata is left untouched.");
        CheckNoRedirect(DnsSessionPolicy.Evaluate(ProcessFlow("S-1-5-21-1-2-3-1001", 4), null), DnsPolicyReason.UnknownIdentity,
            "Missing policy configuration is left untouched.");
    }

    private static void TestDnscacheRequiresTrustedRequesterAttribution()
    {
        SessionProfileBinding[] bindings =
        [
            // A hypothetical service binding must not become the fallback for
            // a request whose original user/session is unavailable.
            new("S-1-5-18", 0, "ffffff"),
            new("S-1-5-21-1-2-3-1001", 4, "a1b2c3"),
            new("S-1-5-21-1-2-3-1002", 9, "d4e5f6")
        ];

        var noRequester = new DnsTrafficIdentity(
            DnsTrafficPath.WindowsDnsClientService,
            FlowOwnerSid: "S-1-5-18",
            FlowOwnerSessionId: 0,
            FlowOwnerIdentityTrusted: true,
            RequesterSid: null,
            RequesterSessionId: null,
            RequesterIdentityTrusted: false);
        DnsSessionPolicySnapshot policy = Snapshot(bindings);
        CheckNoRedirect(DnsSessionPolicy.Evaluate(noRequester, policy), DnsPolicyReason.UntrustedIdentity,
            "A Dnscache-owned flow without original requester attribution is left untouched, not routed as SYSTEM.");

        DnsPolicyDecision requesterA = DnsSessionPolicy.Evaluate(
            DnscacheFlow("S-1-5-21-1-2-3-1001", 4), policy);
        DnsPolicyDecision requesterB = DnsSessionPolicy.Evaluate(
            DnscacheFlow("S-1-5-21-1-2-3-1002", 9),
            Snapshot(bindings, 9, "S-1-5-21-1-2-3-1002"));
        CheckRoute(requesterA, "a1b2c3", "Trusted Dnscache requester metadata routes using the original user/session.");
        CheckRoute(requesterB, "d4e5f6", "A second Dnscache request routes independently when its attribution is supplied.");

        DnsPolicyDecision untrustedRequester = DnsSessionPolicy.Evaluate(
            DnscacheFlow("S-1-5-21-1-2-3-1001", 4, trusted: false), policy);
        CheckNoRedirect(untrustedRequester, DnsPolicyReason.UntrustedIdentity,
            "Untrusted Dnscache requester metadata is left untouched even when syntactically present.");
    }

    private static void TestInvalidAndAmbiguousBindingsFailClosed()
    {
        DnsTrafficIdentity traffic = ProcessFlow("S-1-5-21-1-2-3-1001", 4);
        CheckNoRedirect(DnsSessionPolicy.Evaluate(traffic,
            Snapshot([new("S-1-5-21-1-2-3-1001", 4, "nothex")])), DnsPolicyReason.InvalidProfileId,
            "An invalid target profile is left untouched.");
        CheckNoRedirect(DnsSessionPolicy.Evaluate(traffic,
            Snapshot([new("S-1-5-21-1-2-3-1001", 4, "a1b2c3", Enabled: false)])), DnsPolicyReason.ProfileDisabled,
            "A disabled binding is left untouched.");
        CheckNoRedirect(DnsSessionPolicy.Evaluate(traffic,
            Snapshot([new("S-1-5-21-1-2-3-1001", 4, "a1b2c3"), new("s-1-5-21-1-2-3-1001", 4, "d4e5f6")])),
            DnsPolicyReason.ConflictingBindings,
            "Duplicate case-insensitive SID/session bindings are treated as ambiguous and left untouched.");
        CheckNoRedirect(DnsSessionPolicy.Evaluate(
            new DnsTrafficIdentity((DnsTrafficPath)999, "S-1-5-21-1-2-3-1001", 4, true, null, null, false),
            Snapshot([new("S-1-5-21-1-2-3-1001", 4, "a1b2c3")])),
            DnsPolicyReason.UnsupportedTrafficPath,
            "An unknown traffic path is left untouched.");
    }

    private static DnsSessionPolicySnapshot Snapshot(
        IReadOnlyCollection<SessionProfileBinding> bindings,
        uint selectedSession = 4,
        string selectedSid = "S-1-5-21-1-2-3-1001") => new(selectedSid, selectedSession, bindings);

    private static DnsTrafficIdentity ProcessFlow(string? sid, uint? sessionId, bool trusted = true) => new(
        DnsTrafficPath.PerUserProcess,
        FlowOwnerSid: sid,
        FlowOwnerSessionId: sessionId,
        FlowOwnerIdentityTrusted: trusted,
        RequesterSid: null,
        RequesterSessionId: null,
        RequesterIdentityTrusted: false);

    private static DnsTrafficIdentity DnscacheFlow(string? requesterSid, uint? requesterSessionId, bool trusted = true) => new(
        DnsTrafficPath.WindowsDnsClientService,
        FlowOwnerSid: "S-1-5-18",
        FlowOwnerSessionId: 0,
        FlowOwnerIdentityTrusted: true,
        RequesterSid: requesterSid,
        RequesterSessionId: requesterSessionId,
        RequesterIdentityTrusted: trusted);

    private static void CheckRoute(DnsPolicyDecision decision, string profileId, string description)
    {
        Check(decision.Action == DnsPolicyAction.RouteToProfile
            && decision.ProfileId == profileId
            && decision.Reason == DnsPolicyReason.Routed, description);
    }

    private static void CheckNoRedirect(DnsPolicyDecision decision, DnsPolicyReason reason, string description)
    {
        Check(decision.Action == DnsPolicyAction.NoRedirect
            && decision.ProfileId is null
            && decision.Reason == reason, description);
    }

    private static void Check(bool condition, string description)
    {
        if (!condition) throw new InvalidOperationException("Assertion failed: " + description);
        _assertions++;
    }
}
