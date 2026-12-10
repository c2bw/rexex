# Fleets

A fleet is an optional supervisor for independently configured Rex clients.
Use stable binary aliases. Each client owns a separate control connection,
capability snapshot, attachments and event subscriptions. An alias never
re-routes an RPC. Read-only status aggregation has a per-host deadline,
a bounded concurrency option, and one result per alias.

When a fleet client creates a pane, RexEx binds the returned
`RexEx.Target` to that client and control epoch. Passing it to a different
client with an identical block ID gives a local error. After an epoch change,
rediscover the session and bind previously read IDs using `RexEx.Target.bind/3`.
An instance can restart without changing its host ID, and a client can
reconnect without changing an instance. An SDK epoch covers either change.
Use `RexEx.Server.capabilities/1` to read host and instance identifiers when
available.

Event acknowledgement uses the original client and subscription reference.
Terminal byte handles are owned by their original data owner. Raw and
generated low-level session RPCs still accept explicit IDs and leave their
validation to the caller. Target scoping guards against accidental lookup
and is not an authorization boundary.

The fleet is verified with two simultaneous isolated local Rex 1.0.1 servers
using revisions 30 and 31. See the [endpoint trust ADR](adr/0002-endpoint-trust.md)
for externally authenticated bridges and native remote limitations.

Run the read-only example with two independently authorized Unix sockets:

```sh
export REXEX_SOCKET='/path/to/first socket'
export REXEX_SECOND_SOCKET='/path/to/second socket'
mix run examples/fleet_status.exs
```

With two clean disposable instances, the opt-in live suite adds a two-server
test when both variables are supplied.
