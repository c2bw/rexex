# Architecture

Each caller starts a client under its own application supervision tree. A
client is a supervisor PID with one control GenServer and a DynamicSupervisor
for experimental terminal data connections. The client supervisor restarts
these dependent children together after a child crash. Separate client
instances have independent state.

## Control connection

A monitored dial worker opens a passive Unix socket, upgrades it to
HTTP/1.1 WebSocket, negotiates Rex API revision 30 or 31, and hands the socket to the
control GenServer. Readiness waiters have their own bounded deadlines during
the dial. The GenServer receives one socket chunk at a time and dispatches
responses by ID. The codecs keep wire keys, server error codes and IDs as
strings. Mint and Mint.WebSocket provide HTTP and framing. OTP and built-in
`JSON` supply the remaining runtime primitives.

Pending calls use monotonic deadlines, timers and caller monitors. The
GenServer maintains the request table and replies asynchronously, allowing
out-of-order responses. Timeouts and disconnects after a send report
`:outcome_unknown`; a method can have run on Rex even when its reply is lost.
Local rejections report `:not_sent`. Structured Rex errors carry
`:server_replied`. Reconnects use jittered exponential backoff and negotiate
a fresh SDK epoch. The opt-in resume path can preserve the server-side client.
RexEx makes no automatic request replay.

## Attachments and events

High-level helpers coalesce concurrent attaches to the same session and
reuse successful attachments within one epoch. The connection checks the
attachment and epoch before a dependent RPC can be sent. A new epoch clears
the attachment cache. The raw `RexEx.call/4` API leaves attachment management
to its caller.

Subscriptions belong to the calling process and are removed when it exits.
Credit bounds outstanding deliveries. Per-subscription queue and byte limits
bound backlogs. An overflow, a Rex drop notice, a sequence gap, or a disconnect
invalidates affected subscriptions and sends a loss notice. For session
subscriptions, the view and response sequence establish a starting snapshot.
Compare view revisions when applying later events, which may describe changes
already reflected in the snapshot.

## Terminal tasks and data

Output waits use bounded snapshots with optional exact-prefix comparison.
Exit waits subscribe to lifecycle events before reading process state. Each
wait owns its subscription and removes it on return, including timeout.

Experimental raw data uses a separate Unix WebSocket per target and client.
The client starts at most 32 stream owners. Each owner shares bytes among
monitored subscribers with separate credit and buffers. Losing the last
subscriber closes its data connection. Control disconnects invalidate data
owners. A new stream gets a fresh ticket, so the API has no continuity
guarantee across control loss. An opt-in data-only resume can preserve the
stream if Rex confirms the same channel at the consumed byte offset. Raw
output contains Ghostty snapshot bytes and Rex protocol metadata alongside
terminal program bytes.

Stopping a client releases its sockets, monitors, and timers. A session on
Rex has its own lifecycle. Code that creates a disposable session should
destroy its specific ID in an `after` block.
