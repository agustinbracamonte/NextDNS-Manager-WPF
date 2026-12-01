using System.Globalization;

namespace SessionSidFilteringPolicy;

/// <summary>
/// Identifies the kind of DNS flow presented to the policy model. This is
/// descriptive input only; the prototype does not observe Windows traffic.
/// </summary>
public enum DnsTrafficPath
{
    PerUserProcess,
    WindowsDnsClientService
}

/// <summary>Decision returned by the pure policy evaluator.</summary>
public enum DnsPolicyAction
{
    NoRedirect,
    RouteToProfile
}

public enum DnsPolicyReason
{
    Routed,
    UnknownIdentity,
    UntrustedIdentity,
    OutsideSelection,
    NoProfileBinding,
    ConflictingBindings,
    ProfileDisabled,
    InvalidProfileId,
    UnsupportedTrafficPath
}

/// <summary>
/// Synthetic identity evidence supplied to the policy. For a process-owned
/// flow, use the flow owner's token SID and session. For Dnscache, the owner
/// normally identifies the shared service, so the policy requires trusted
/// original-requester metadata instead.
/// </summary>
public sealed record DnsTrafficIdentity(
    DnsTrafficPath Path,
    string? FlowOwnerSid,
    uint? FlowOwnerSessionId,
    bool FlowOwnerIdentityTrusted,
    string? RequesterSid,
    uint? RequesterSessionId,
    bool RequesterIdentityTrusted);

/// <summary>A configured profile assignment for one exact SID and session.</summary>
public sealed record SessionProfileBinding(
    string UserSid,
    uint SessionId,
    string ProfileId,
    bool Enabled = true);

/// <summary>
/// Synthetic active selection. Only flows attributed to this exact SID and
/// session are eligible for redirection; all other traffic remains untouched.
/// </summary>
public sealed record DnsSessionPolicySnapshot(
    string SelectedUserSid,
    uint SelectedSessionId,
    IReadOnlyCollection<SessionProfileBinding>? Bindings);

public sealed record DnsPolicyDecision(
    DnsPolicyAction Action,
    string? ProfileId,
    DnsPolicyReason Reason)
{
    public bool ShouldRedirect => Action == DnsPolicyAction.RouteToProfile;
}

/// <summary>
/// Pure routing model for tests and design exploration. It has no Windows,
/// WFP, network, persistence, or service dependencies.
/// </summary>
public static class DnsSessionPolicy
{
    public static DnsPolicyDecision Evaluate(
        DnsTrafficIdentity? traffic,
        DnsSessionPolicySnapshot? policy)
    {
        if (traffic is null || policy?.Bindings is null)
            return NoRedirect(DnsPolicyReason.UnknownIdentity);

        string? sid;
        uint? sessionId;
        switch (traffic.Path)
        {
            case DnsTrafficPath.PerUserProcess:
                if (!traffic.FlowOwnerIdentityTrusted)
                    return NoRedirect(DnsPolicyReason.UntrustedIdentity);
                sid = traffic.FlowOwnerSid;
                sessionId = traffic.FlowOwnerSessionId;
                break;

            case DnsTrafficPath.WindowsDnsClientService:
                // Do not fall back to the Dnscache process/service SID. That
                // identity is shared and cannot select the requesting user's profile.
                if (!traffic.RequesterIdentityTrusted)
                    return NoRedirect(DnsPolicyReason.UntrustedIdentity);
                sid = traffic.RequesterSid;
                sessionId = traffic.RequesterSessionId;
                break;

            default:
                return NoRedirect(DnsPolicyReason.UnsupportedTrafficPath);
        }

        if (sessionId is null || !TryNormalizeSid(sid, out string normalizedSid))
            return NoRedirect(DnsPolicyReason.UnknownIdentity);
        if (!TryNormalizeSid(policy.SelectedUserSid, out string selectedSid))
            return NoRedirect(DnsPolicyReason.UnknownIdentity);
        if (sessionId.Value != policy.SelectedSessionId
            || !string.Equals(normalizedSid, selectedSid, StringComparison.Ordinal))
            return NoRedirect(DnsPolicyReason.OutsideSelection);

        SessionProfileBinding[] matches = policy.Bindings
            .Where(binding => binding is not null
                && binding.SessionId == sessionId.Value
                && TryNormalizeSid(binding.UserSid, out string bindingSid)
                && string.Equals(bindingSid, normalizedSid, StringComparison.Ordinal))
            .ToArray();

        if (matches.Length == 0)
            return NoRedirect(DnsPolicyReason.NoProfileBinding);
        if (matches.Length > 1)
            return NoRedirect(DnsPolicyReason.ConflictingBindings);

        SessionProfileBinding match = matches[0];
        if (!match.Enabled)
            return NoRedirect(DnsPolicyReason.ProfileDisabled);
        if (!IsValidProfileId(match.ProfileId))
            return NoRedirect(DnsPolicyReason.InvalidProfileId);

        return new DnsPolicyDecision(
            DnsPolicyAction.RouteToProfile,
            match.ProfileId.ToLowerInvariant(),
            DnsPolicyReason.Routed);
    }

    private static DnsPolicyDecision NoRedirect(DnsPolicyReason reason) =>
        new(DnsPolicyAction.NoRedirect, ProfileId: null, reason);

    private static bool IsValidProfileId(string? value) =>
        value is { Length: 6 }
        && value.All(character => character is >= '0' and <= '9'
            or >= 'a' and <= 'f'
            or >= 'A' and <= 'F');

    private static bool TryNormalizeSid(string? value, out string normalized)
    {
        normalized = string.Empty;
        if (string.IsNullOrEmpty(value) || !value.StartsWith("S-1-", StringComparison.OrdinalIgnoreCase))
            return false;

        string[] parts = value.Split('-');
        if (parts.Length < 3 || parts.Length > 18 || !string.Equals(parts[0], "S", StringComparison.OrdinalIgnoreCase))
            return false;
        if (!TryParseUnsigned(parts[1], out uint version) || version != 1)
            return false;
        if (!TryParseUnsigned(parts[2], out ulong authority) || authority > 0x0000FFFFFFFFFFFFUL)
            return false;

        for (int index = 3; index < parts.Length; index++)
        {
            if (!TryParseUnsigned(parts[index], out uint _))
                return false;
        }

        normalized = string.Join('-', parts.Select(part => part.ToUpperInvariant()));
        return true;
    }

    private static bool TryParseUnsigned(string value, out uint parsed) =>
        uint.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out parsed);

    private static bool TryParseUnsigned(string value, out ulong parsed) =>
        ulong.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out parsed);
}
