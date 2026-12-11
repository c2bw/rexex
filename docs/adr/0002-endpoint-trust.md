# ADR 0002. Endpoint trust on Linux

Native remote operation is deferred. The documented Rex modes are SSH with a
Rex helper, native Tailscale, Tailscale Serve, and plain HTTP. SSH transport
setup is performed by Rex's clients. Tailscale modes rely on the network
and server principal policy. Plain HTTP anonymous mode grants the server
account's permissions to every admitted connection. No authorized private
remote Rex endpoint was supplied for end-to-end testing.

| Endpoint | Authentication and encryption | RexEx verification |
| --- | --- | --- |
| Local Unix path | Linux socket permissions and Rex peer credentials | Protocol and revision negotiation |
| Experimental caller-managed Unix bridge | Caller verifies the external authenticated channel and explicitly authorizes its remote principal | Same negotiation plus an expected Rex host ID comparison before the client becomes ready |
| Native SSH, HTTP, HTTPS, Tailscale, pairing | External transport and server-specific requirements | Rejected by the endpoint parser |

Only use the bridge when the server administrator has explicitly authorized
that path and its remote account. The caller must enforce host cryptographic
identity, protect both socket directories, prohibit unauthorized peers, and
ensure the channel remains encrypted and authenticated end to end.
A Rex host ID is an application-level check for a wrong server on a trusted
channel. It cannot authenticate an untrusted proxy. The server instance ID
identifies a process incarnation. The SDK epoch identifies one connection.

The bridge sends one read-only identity query before exposing readiness.
A missing or mismatching identity, invalid reply, or refused query closes
the connection and reports an error. RexEx has no fallback to another host,
listener, or transport. Bridge endpoints disable reconnect-token offers by
default and disable data channels unless the caller explicitly opts in with
`Endpoint.bridge(path, expected_host_id, data: true)` on a private,
caller-authenticated Unix bridge socket. Endpoint inspection omits paths and
identities.

Rex device policy is administered and enforced by Rex. This SDK does not
change it, enable network listeners, pair devices, or manage credentials.
The bridge is experimental and verified only with a controlled Unix-socket
peer. Remote use requires separate authorization and an integration run.
[Remote access](https://www.superlogical.com/rex/docs/linux/remote-access) ·
[Device policy](https://www.superlogical.com/rex/docs/server/device-policy)
