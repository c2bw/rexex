# Loopback forwarding

`RexEx.Forwards.open/2` requires a Unix client or a bridge opened with
`data: true`, an explicit session, and a destination on the Rex machine. The listener is on the SDK machine. Both
addresses must be the literal IPv4 loopback address `127.0.0.1`. Port 0 on
the listener selects an available port. Use the returned handle's
`address` to connect. The opening process owns the handle. Call
`RexEx.Forwards.close/2` from that process when finished.

The local listener is opened before the SDK creates a detached
`com.superlogical.tunnel.dial` block through `session.new_block`.
The SDK attaches first, so that Rex makes its client the block owner.
Each accepted connection requests a single-use ticket with `data.connect`
and a distinct `conn:` reference. The relay uses `rex.data.bytes.v1` at
`/api/data`. A binary empty message half-closes one direction. For a
successful relay, both directions reach EOF before normal close. Abrupt
closes end the relay. The SDK opens no replacement stream for it.

Each control client owns at most 16 forward processes. Each forward has a
bounded connection count, kernel accept backlog, and per-relay setup,
idle, and write deadlines. Active-once reads and bounded writes provide
backpressure in both directions. A write waits up to `:idle_timeout` for a
paused peer. An owner that dies or explicitly closes
its handle releases the listener and its relay sockets.

Explicit close uses the original SDK epoch to close only the created
detached block. If the control connection disappears, local resources close
immediately and the owner receives `{:rex_ex_forward, pid, {:closed, reason, cleanup}}`.
A `:cleanup_unknown` result includes the owned target when available.
Reconcile it on the verified Rex instance. A reconnect never recreates
the forward or closes its block on a replacement server.

Verified on Rex 1.0.1 at revisions 30 and 31 with isolated loopback echo
sockets, binary traffic, simultaneous relays, half-close, port collision,
owner cancellation, and control loss. Forwarding over a bridge is
experimental, and reverse forwarding is deferred. The restriction to loopback is an SDK input
policy and does not constrain a compromised server.

Setup shares the `:timeout` budget across mailbox admission, attachment,
block creation and readiness. The listener starts accepting when the
caller acknowledges the handle. On a timeout before that acknowledgement,
the worker closes the socket and any relay before attempting remote
cleanup. A pending TCP handshake may have reached the kernel backlog
before the listener closes.

A timed-out creation may return `:outcome_unknown` with the session ID and
a unique block label. The SDK looks for that exact label and verified tunnel
creator on the original connection epoch, and closes a uniquely matching
block. It sends `{:rex_ex_forward_setup, label, cleanup}` to the opening
process when it has a cleanup result. An absent match alone cannot rule out
a late creation. If a known block's close outcome is unknown, the SDK makes
a bounded read-only check for the original block ID. Unresolved cases
report `:cleanup_unknown` for manual reconciliation. The SDK never replays
the creation or close mutation.
