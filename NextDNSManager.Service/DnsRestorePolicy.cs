using System.Net;

namespace NextDNSManager.Service;

internal enum DnsRestoreDecision
{
    RestoreOriginal,
    AlreadyRestored,
    ChangedExternally,
    PendingUnavailable,
    PendingUnconfirmedLoopback
}

internal readonly record struct DnsPendingFamilies(bool IPv4, bool IPv6)
{
    internal bool Any => IPv4 || IPv6;
}

/// <summary>Pure DNS ownership and pending-family rules used by restoration.</summary>
internal static class DnsRestorePolicy
{
    internal static DnsRestoreDecision Classify(
        bool adapterPresent,
        bool familyAvailable,
        IReadOnlyList<string> original,
        IReadOnlyList<string>? current,
        bool ipv6)
    {
        ArgumentNullException.ThrowIfNull(original);

        if (!adapterPresent || !familyAvailable || current is null)
            return DnsRestoreDecision.PendingUnavailable;

        if (AddressListsEqual(current, original))
        {
            return original.Any(address => IPAddress.TryParse(address, out IPAddress? parsed) && IPAddress.IsLoopback(parsed))
                ? DnsRestoreDecision.PendingUnconfirmedLoopback
                : DnsRestoreDecision.AlreadyRestored;
        }

        // The manager writes loopback as the adapter's DNS server. If another
        // resolver was added beside it, the manager's entry still needs removal;
        // otherwise deactivation can leave DNS pointing at a stopped local CLI.
        if (ContainsAddress(current, ipv6 ? IPAddress.IPv6Loopback : IPAddress.Loopback))
            return current.Count == 1 ? DnsRestoreDecision.RestoreOriginal : DnsRestoreDecision.PendingUnconfirmedLoopback;

        return DnsRestoreDecision.ChangedExternally;
    }

    internal static DnsPendingFamilies KeepPendingFamilies(
        bool ipv4Supported,
        bool ipv4Pending,
        bool ipv6Supported,
        bool ipv6Pending) => new(
            ipv4Supported && ipv4Pending,
            ipv6Supported && ipv6Pending);

    internal static bool IsPending(DnsRestoreDecision decision) => decision is
        DnsRestoreDecision.RestoreOriginal or
        DnsRestoreDecision.PendingUnavailable or
        DnsRestoreDecision.PendingUnconfirmedLoopback;

    internal static bool ContainsLoopback(IEnumerable<string> addresses) =>
        addresses.Any(address => IPAddress.TryParse(address, out IPAddress? parsed) && IPAddress.IsLoopback(parsed));

    private static bool ContainsAddress(IReadOnlyList<string> addresses, IPAddress expected) =>
        addresses.Any(address => IPAddress.TryParse(address, out IPAddress? parsed) && parsed.Equals(expected));

    private static bool AddressListsEqual(IReadOnlyList<string> left, IReadOnlyList<string> right)
    {
        if (left.Count != right.Count) return false;
        for (int index = 0; index < left.Count; index++)
        {
            if (!IPAddress.TryParse(left[index], out IPAddress? leftAddress) ||
                !IPAddress.TryParse(right[index], out IPAddress? rightAddress) ||
                !leftAddress.Equals(rightAddress))
                return false;
        }
        return true;
    }
}
