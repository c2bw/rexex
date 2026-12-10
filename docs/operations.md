# Linux operations and release evidence

Use an explicit Unix socket per Rex instance. For a live infrastructure
demo or test, run two isolated local instances as described in the
[protocol notes](protocol.md) and set `REXEX_SOCKET` and
`REXEX_SECOND_SOCKET`. Both variables must point to separate, authorized
test instances on the same Linux machine.

| Symptom | Interpretation and recovery |
| --- | --- |
| `:unsupported_revision` | Select revision 30 or 31, or compare the server catalog against the pinned contracts. |
| `:endpoint_identity` | Verify the expected host ID and the externally authenticated path. The identity gate closes the socket on refusal or mismatch. |
| `:foreign_target` or `:connection_changed` | Rediscover the session on the intended client and use a new scoped target. |
| `:outcome_unknown` | Check server state before repeating an operation that might already have executed. |
| `:event_loss` or `:stream_loss` | Acquire a new snapshot or data subscription. A resumed control client still has an event gap. |
| `:cleanup_unknown` | The listener stopped, but RexEx could not confirm close of the owned block. Reconcile only that exact target on the original verified server. |
| `:unsafe_destination` or `:destination_exists` | Use a safe local directory and an absent destination. A transfer never replaces a path. |

Stable release evidence covers Linux Unix sockets, local multi-server
ownership, IPv4 loopback forwarding, and single-file downloads. The
experimental bridge identity check is verified with a controlled Unix peer.
There was no authorized live remote environment. Native remote connectivity,
reverse forwarding, and uploads remain deferred. The optional package
dependency is Telemetry. The core transport uses Mint, Mint.WebSocket and OTP.

The trust boundary and non-public bind defaults are documented in the
[endpoint ADR](adr/0002-endpoint-trust.md), [forwarding](forwarding.md), and
[downloads](files.md). A local policy names trusted inputs for this SDK.
It does not limit an independently compromised server or the permissions
granted by Rex's authenticated account.

## RPC deadlines and overload

Public control operations use a monotonic deadline. The budget includes
admission, time waiting inside the control mailbox, any required session
attachment, encoding, socket send and response. For typed APIs that do not
accept a per-call timeout, use the client `:timeout` option. Local
filesystem calls and scheduler delays can delay progress, so a deadline is
a cancellation boundary for the operation and does not guarantee precise
wall-clock scheduling.

- `:not_sent` means the requested operation did not commit to transport.
  A prerequisite such as `session.attach` may already have reached Rex.
- `:server_replied` means the server sent a response, including a server
  error or a reply RexEx could not interpret as the expected typed result.
- `:outcome_unknown` means transport committed before loss or timeout.
  Transport may have sent none, some, or all of the bytes. Treat a mutation
  as potentially executed and reconcile before trying it again.

The connection admits at most `:max_queued` waiting SDK calls (default 128,
range 1–4096) independently of `:max_pending` in-flight request callers.
Under contention calls fail immediately with `:busy` and `:not_sent` if
admission is full. A reserved slot stays occupied while an expired SDK
message remains queued. Limits describe SDK traffic. Process monitors,
timers and socket activity may also appear in `mailbox_depth`.
`RexEx.stats/1` reports `queued_calls`, `pending` and `mailbox_depth`
and is subject to admission. A check against v0.3.0 held the control process and measured 2,000
queued calls with `:max_pending` set to 4. With v0.3.1, the deterministic
flood tests held the process in both ready and handshaking states. Of
2,000 callers per run, 16 SDK calls entered the mailbox and timed out
before send. The other 1,984 received `:busy`.

A terminal stream owner is keyed by the control process, its epoch and the
terminal's session and block IDs. If a previous owner is still closing,
a subscription to the same IDs in a new epoch can return `:stream_closing`.
