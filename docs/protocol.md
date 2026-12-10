# Rex API revision 31

## Evidence and scope

Verified on 2026-12-10 against an isolated Rex 1.0.1 server on Linux x86_64.
`server.version` reported build commit `fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0`,
build timestamp `2026-12-03T16:21:45Z`, `dirty: false`, and newest API revision
31. The server supports revisions 0 through 31 and omits the zero-valued
`api_min_revision` from the version result. RexEx requests and requires a
**negotiated revision of 31**. The revision advertised in `server.version`
describes the server's range.

The server served its protocol guide at `GET /llms.txt` and method schemas
at `GET /api/help`. Read-only CLI discovery also returned the method list,
`server.version`, and the schemas for `server.version`, `session.create`,
`session.attach` and `session.view`. The online documentation describes
discovery. The server's own guide and schemas pin the wire contract.
[Official Server API guide](https://www.superlogical.com/rex/docs/automate/server-api) ·
[Methods](https://www.superlogical.com/rex/docs/reference/api) ·
[Events](https://www.superlogical.com/rex/docs/reference/events) ·
[Changelog](https://www.superlogical.com/rex/changelog)

Reviewed the TypeScript SDK's configuration, control client, generated method
schemas and architecture at commit `3abc1b2183b511d9241a1216b0f10bb4aef3de0c`.
Its revision 18 snapshot explains the original control and data connections
and its use of a direct dial for Unix paths containing spaces. The Elixir
implementation is original. [Reference architecture](https://github.com/dmmulroy/rex-sdk/blob/3abc1b2183b511d9241a1216b0f10bb4aef3de0c/docs/architecture.md) ·
[Revision 18 protocol snapshot](https://github.com/dmmulroy/rex-sdk/blob/3abc1b2183b511d9241a1216b0f10bb4aef3de0c/docs/research/rex-api-revision-18.md)

## Local transport and discovery

- M0 takes an explicit absolute Unix socket path. Mint dials it as
  `{:local, path}` with OTP's required port argument `0`. The HTTP request
  uses `Host: localhost`. Paths containing spaces worked with both the
  real server and the offline peer.
- The installed CLI's explicit `-S` socket path took precedence over
  `REX_SERVER`. Rex documents `REX_SERVER` as the endpoint injected into
  terminals, and `rex server status` reports its current endpoint. The
  personal Linux CLI dial on this host was `/run/user/<uid>/rex/server.sock`,
  including when tested with a custom or unset `XDG_RUNTIME_DIR`. The host
  also had a shared server at `/run/rex/server.sock` with group-restricted
  access.
- The historical SDK describes Linux XDG-based fallbacks. Linux behavior on
  hosts without `/run/user/<uid>` remains unverified. Automatic discovery,
  `unix://` decoding, host labels, TCP and TLS/Tailscale were outside the M0 API.

## Control connection

| Step | Revision 31 contract |
| --- | --- |
| HTTP upgrade | `GET /api/control` with WebSocket subprotocol `rex.control.v1`. RexEx checks the selected subprotocol before sending hello. |
| Hello | One uncompressed JSON text message, under 512 bytes and sent within 5 seconds of upgrade. RexEx sends `type: "hello"`, both revision fields set to 31, and a client object with kind `other` and name `RexEx`. An omitted reconnect token starts a fresh client. |
| Welcome | The first Rex message has `type: "welcome"`, `protocol: "rex.control.v1"`, the negotiated `api_revision`, and `limits.max_message_bytes`. Rex documents a minimum limit of 65,536 bytes. The tested server's guide gives 1,048,576 bytes. |
| Request | One JSON text object with `type: "request"`, a nonempty string `id`, and `method: "server.version"`. The version method takes no arguments, so RexEx omits `payload`. It needs no session attachment. |
| Response | One JSON text object with `type: "response"`, the echoed `id` and an integer `seq`. Success carries `payload`. Failure carries `error` with string `code` and `message` plus integer `status`. |
| Version payload | Required fields are strings `rex_version` and `platform` and boolean `dirty`. Optional fields include `commit`, nullable `built_at` and the revision bounds. RexEx returns the string-keyed payload and preserves additional fields. |
| Events | Unsolicited objects carry `type: "event"`, a connection-local `seq`, and an event object in `payload`. A response's `seq` is the event watermark from before the request started. M0 reads through unrelated messages while waiting for the correlated response. |

The probe answers pings and sends a normal close after the correlated reply.
It replies to a peer close with the peer's close frame. The guide documents
1002 for protocol errors, 1003 for binary control data, 1007 for invalid UTF-8,
1008 for incompatible revision ranges or event backlog, and 1009 for message
size failures. EOF without a close frame is possible, including when hello
never arrives. The offline peer exercises close handling. The full close matrix
and reconnect behavior remain to be exercised against real Rex.

The calling process owns a passive Mint HTTP/1.1 connection and its WebSocket
state. OTP provides Unix sockets and built-in `JSON` encodes and decodes the
messages. The probe uses one monotonic receive deadline across upgrade, hello
and RPC, a 1 MiB local message ceiling and a 2 MiB budget for reads
while decoding an incomplete WebSocket message. It applies the smaller of the server and local message ceilings after
welcome. It releases the socket on every exit path. M1 can move ownership into
a supervised connection process and add asynchronous RPC correlation.
[Mint](https://mint.hexdocs.pm/Mint.HTTP.html) ·
[Mint.WebSocket](https://mint-web-socket.hexdocs.pm/Mint.WebSocket.html)

## Findings for later milestones

- Revision 31 discovery shows optional `session.create` input fields
  `idempotency_key`, `initial_windows` and `label`, with required
  `session_id` in the result. `session.attach` requires `session_id` and
  returns `client_id` and `view`. `session.view` requires `session_id`;
  its result requires `session_id` and `revision`.
- The guide requires an attachment for ordinary session-scoped operations.
  Terminal block methods use qualified names such as
  `com.superlogical.terminal.write` and put `session_id`, `block_id` and
  `args` inside the request's `payload`.
- The guide confirms `GET /api/data` with `rex.data.terminal.v1`. After
  attaching to the session, `data.connect` issues a one-use ticket. The
  data connection uses a binary HELLO (one opcode byte plus the 16 decoded
  ticket bytes) and a 32-byte WELCOME. Terminal data includes a snapshot,
  output bytes and nonce-tagged terminal metadata. The guide also describes
  byte-counted resume. M0 verified these details from documentation only.
- The guide describes control reconnect tokens and event loss while
  disconnected. Begin M1 with fresh connections and invalidate old state.
  A disconnected request can already have run, so an ambiguous request
  must never be replayed automatically.

## Reproduce the checks

The [revision 31 fixture](../test/fixtures/revision_31.json) is a minimal
synthetic exchange derived from the Rex 1.0.1 guide and observed version result.
It excludes reconnect tokens, IDs assigned by the server, and local paths.

```sh
mix test --exclude live
```

To reproduce against a live Rex without using the personal or shared listeners,
start a dedicated foreground server in one shell:

```sh
rexex_dir=$(mktemp -d)
mkdir "$rexex_dir/runtime"
touch "$rexex_dir/init.lua"
env XDG_RUNTIME_DIR="$rexex_dir/runtime" XDG_CONFIG_HOME="$rexex_dir/config" \
    XDG_STATE_HOME="$rexex_dir/xdg-state" XDG_DATA_HOME="$rexex_dir/data" \
    XDG_CACHE_HOME="$rexex_dir/cache" \
    rex server run --listen "unix://$rexex_dir/rex dev.sock" \
    --state-dir "$rexex_dir/state" --config "$rexex_dir/init.lua" \
    --restore=false --exit-empty=false --tailscale=false
```

In another shell, export `REXEX_SOCKET` with that server's absolute socket
path. The test command runs the Elixir probe. The remaining commands inspect
the server help and schemas so they can be independently compared with this note.

```sh
export REXEX_SOCKET='/path/to/temporary/rex dev.sock'
REXEX_LIVE=1 mix test --only live
curl --unix-socket "$REXEX_SOCKET" http://localhost/llms.txt
curl --unix-socket "$REXEX_SOCKET" http://localhost/api/help
rex --autostart=false -S "$REXEX_SOCKET" api call server.version
rex --autostart=false -S "$REXEX_SOCKET" api list --json
for method in server.version session.create session.attach session.view; do
  rex --autostart=false -S "$REXEX_SOCKET" api describe "$method" --json
done
```

Stop the dedicated foreground instance with Ctrl+C in its shell.

## Supervised client

M1 uses the same Mint upgrade and welcome exchange as the probe. A monitored
dial worker owns the passive socket through negotiation and transfers ownership
to the connection GenServer. Readiness waiters have independent deadlines.
A ready connection rearms the socket once per chunk, correlates responses by
ID, and cancels request timers and caller monitors on every completion path.

An interrupted request reports `:outcome_unknown` if it reached the send path.
New requests during a disconnect report `:not_ready`. Fresh reconnects use
jittered exponential backoff and increment the connection epoch. The client
does not send a reconnect token or replay any request.

Explicit `:socket` takes precedence over `REX_SERVER`. Local absolute paths
and local `unix:///...` URIs are accepted from the environment. With neither
set, Linux uses the observed `/run/user/<uid>/rex/server.sock` path. Pass an
explicit path on Linux systems using a different runtime layout.

## Workspace and terminal methods

M2 exercised session create, list, attach, view and destroy and window create,
focus and close against the isolated Rex 1.0.1 server. It also exercised pane
split, focus, resize and close, and terminal write, format and process queries.
The terminal shell-flavor options were obtained with `block_creator.list`.
A layout is a `block` node containing a flavor and optional options, or a
`split` node with direction and before/after children.

High-level helpers coalesce in-flight attaches per session and cache successful
attachments for the current connection epoch. Dependent requests carry that
epoch and are rejected locally if the connection changes first. Raw calls
continue to use the caller's attachment state. Session and initial window
results normalize target IDs and retain the original server payload.

The terminal format RPC may return partial content when `max_bytes` is set.
An `id` marks a result that has more data. The snapshot helper exposes that
metadata for the caller to handle.

## Events, waits and data streams

The SDK tracks the connection-local event sequence from 1, including events a
subscriber filters out. A skip, duplicate, `event_dropped` or disconnect
invalidates outstanding subscriptions. A replacement subscription starts in
the current epoch. Session subscriptions buffer before attaching and deliver
only events above the returned response sequence. To update a cached view,
also compare the event revision with the view's revision because later
events can describe changes already present in the response.

The revision 31 `block_creator.list` result confirms the terminal
`child_exited` control event, whose payload holds an integer `exit_code`.
It arrives as a session event containing a `block_event` with that name.
The wait for exit subscribes before querying `com.superlogical.terminal.process`.
The control event catalog has no general terminal-output event. Output waits
use bounded snapshot reads with a periodic fallback and listen for lifecycle
events. The optional prefix baseline applies only when alignment is exact;
it describes observable snapshot text, including any echoed input.

Verified the experimental raw data subscriber against Rex 1.0.1. It acquired
a one-use ticket with `data.connect`, upgraded to `rex.data.terminal.v1`, sent
opcode 0x01 with the decoded 16-byte ticket, and accepted the 32-byte WELCOME
with its nonzero nonce. Two subscribers shared one connection and observed
output and nonce-tagged terminal exit metadata. Incoming binary messages
are bounded at 65,536 bytes and delivered as opaque bytes. The deterministic
offline peer exercised fragmented binary frames, ping/pong, and hard closure.
The SDK keeps tickets and reconnect tokens internal. It signals stream loss
on interruption and opens a fresh stream on a new subscription. Stream resume
and rendering the Ghostty snapshot format are outside the v0.1.0 API.

## R1 terminal input verification

Rex 1.0.1 advertises `block.event` and `client.key` on both tested
revisions. `block.event` carries a paste event and literal text directly
to the block. `client.key` takes the physical event fields and can route
through client key bindings before the terminal. The test suite submitted
literal text using a paste followed by a physical Enter key and checked a
marker produced by the owned shell. The input acknowledgements describe
delivery or handling. Command completion requires separate evidence.

The public Rex API describes an atomic `input` block method. The available
authorized Rex 1.0.1 server omitted it from both catalogs and returned
`method_not_found` when probed. Keep native atomic input pending newer
live evidence and avoid composing separate calls as an atomic operation.
[Official server API](https://www.superlogical.com/rex/docs/reference/api).
