# Session/SID filtering policy prototype

This is a pure, synthetic model for exploring DNS profile selection by Windows
session ID and user SID. It only evaluates supplied values and returns either
`NoRedirect` or a profile ID. It does not inspect Windows tokens or traffic, use WFP,
open sockets, configure DNS, or write to the system.

For a flow owned by a per-user process, the model uses trusted flow-owner SID
and session metadata. For a flow owned by the Windows DNS Client service
(`Dnscache`), the service identity is shared and is not enough to identify the
requesting user. The model therefore requires trusted original-requester SID
and session metadata; it never falls back to the service SID. If attribution is
missing or untrusted, it returns `NoRedirect`, meaning the flow remains
unchanged. Unknown identities and identities outside the selected SID/session
pair are never blocked or redirected by this model, including a different
account in the selected session. That safe passthrough also means it cannot
promise protection for the selected user when attribution is missing.
The `trusted` flags are synthetic inputs, not a mechanism that obtains or
validates identity.

This prototype does not establish that Windows or a driver can supply the
requester's identity at the interception point, does not cover cache hits,
simultaneous sessions, direct DNS, application DoH, VPNs, TCP/UDP, or IPv4/IPv6,
and is not connected to the Manager or a driver. It is not evidence that
per-user filtering is implemented.

Run synthetic tests without network or system changes from the repository root:

```powershell
dotnet run --project .\tests\SessionSidFilteringPolicyTests\SessionSidFilteringPolicyTests.csproj -c Release
```
