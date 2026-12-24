# Changelog

## Unreleased

### Changed

- Requires Mint 1.12 or later, which resolves published security advisories.

### Fixed

- `RexEx.Workspace.with_session/3` applies `:cleanup_timeout` when opening the
  session fails after Rex created it.
- A payload that cannot be encoded as JSON, such as one containing invalid UTF-8
  or an improper list, returns `:invalid_payload` without stopping the shared
  connection.
- `RexEx.Exec.start/3` and `run/3` with `:session_id` close the window they
  created when Rex returns a malformed block list for it.
- A detach or destroy that times out, or whose caller exits, no longer leaves the
  session marked as attached. The next operation attaches again.
- `RexEx.Clients.perform/4` waits at least as long as `:timeout_ms`. The client's
  RPC timeout previously ended longer actions early.
- `RexEx.Server.readiness/2` applies one deadline to the readiness wait and the
  version request, and rejects unknown options.
- A `RexEx.Forwards` forward no longer closes when a burst of unrelated events
  exceeds its event capacity. It now receives only closures from its own session.
- Forwards no longer lose event capacity when the client is too busy to accept an
  acknowledgement.
- Forwarded connections survive a peer that pauses reading for up to
  `:idle_timeout`. They previously closed after one or two seconds, losing data.
- `RexEx.Terminals.wait_for_exit/3`, `wait_for_output/4`, and `RexEx.Exec` report
  an exit without first waiting on a stalled connection.

## 0.1.2

- Added `undoable: true` option to `RexEx.Blocks.close/3`, `RexEx.Windows.close/4`, and `RexEx.Sessions.destroy/3`, paired with `RexEx.Clients.undo_close/1` (`client.undo_close`).
- Added `RexEx.Clients.action/3` (`client.action`), `RexEx.Clients.perform/4` (`client.perform`), and `RexEx.Clients.reply/3` (`client.reply`) for server-coordinated client action dispatch and reply handling.

## 0.1.1

### Added
- `RexEx.Endpoint.bridge/3` now accepts an opt-in `data: true` option (default
  `false`, preserving backwards-compatible control-only bridges). Once the
  mandatory `server.status` host-ID identity check succeeds on the control
  channel, opt-in data bridges permit `RexEx.Terminals.subscribe_stream/3`,
  `RexEx.Forwards.open/2`, and `RexEx.Files.download/5` over that same verified
  caller-managed bridge Unix socket. `resume: true` remains disabled on bridge
  endpoints.
- `RexEx.Server.readiness/2` bounded readiness helper combining `await_ready/2`
  and `server.version/1`.

## 0.1.0

First public Hex release of `rex_ex`, consolidating the verified Elixir/OTP SDK
for Rex API revisions 30 and 31 over local Unix sockets.

### Core client & protocol
- Direct HTTP/1.1 WebSocket transport (`Mint` + `Mint.WebSocket`) over local
  Unix-domain sockets with revision 30 and 31 negotiation and native catalog
  introspection (`RexEx`, `RexEx.Server`, `RexEx.Capabilities`, `RexEx.Endpoint`).
- Caller-owned OTP supervisor per client with single monotonic deadlines across
  admission, mailbox wait, transport send, and server reply.
- Bounded request admission (`:max_pending`, `:max_queued`), explicit error
  outcomes (`:not_sent`, `:outcome_unknown`, `:server_replied`), and strict
  no-replay semantics for ambiguous mutations (`RexEx.Error`).
- Target scoping to originating client and control epoch (`RexEx.Target`) and
  raw RPC escape hatches (`RexEx.call/4`, `RexEx.Blocks.call_method/4`).
- Optional asynchronous Telemetry integration and bounded resource statistics
  (`RexEx.stats/1`).

### Composable workflows, workspaces, terminals & events
- `RexEx.Exec`: direct command execution (`shell: "none"`,
  `exit_on_completion: false`) with exit status, monotonic deadlines, bounded
  output snapshots with explicit truncation flags, Ctrl+C interrupt,
  cancellation, and bounded teardown with explicit cleanup status reporting.
- `RexEx.Workspace`: composable session handle with `open/2`, bracketed
  `with_session/3`, `split/4`, `new_window/3`, `focus/2`, `events/2`, and
  `close/1`.
- `RexEx.Events` and `RexEx.Event`: typed control event decoding without
  dynamic atoms, bounded acknowledged subscriptions with snapshot watermarks,
  and lazy acknowledged `RexEx.Events.stream/2` with explicit `{:gap, error}`
  signaling on loss.
- `RexEx.ProgramStatus`: typed OSC 7501 Program Status record decoding and
  pure event reducer (`apply_event/2`).
- `RexEx.Sessions`, `RexEx.Windows`, `RexEx.Blocks`, `RexEx.Layers`,
  `RexEx.Layout`, `RexEx.Targets`, `RexEx.Clients`, `RexEx.Hosts`, and
  `RexEx.Terminals` (input, paste, physical keys, interrupt, snapshots, blob
  reads, output/exit waits, process metadata, and resume records).

### Linux infrastructure & experimental features
- `RexEx.Fleet`: supervised multi-client ownership under explicit binary
  aliases.
- `RexEx.Forwards`: owned IPv4 loopback TCP forwarding through native Rex
  tunnel blocks with half-close and cancellation cleanup.
- `RexEx.Files`: bounded single-file downloads with optional digest checks and
  Linux atomic no-overwrite publication (macOS publication deferred pending
  verified Darwin ACL policy).
- Experimental (explicitly labeled): raw terminal byte streaming
  (`RexEx.Terminals.subscribe_stream/3`, `stream/3`), opt-in control/data
  resumption (`resume: true`), and caller-managed local Unix bridge identity
  checks (`RexEx.Endpoint.bridge/2`).

### Schema tooling, conformance & documentation
- Pinned structural manifests for revisions 30 and 31 with deterministic
  offline binding generation (`RexEx.Schema`, `RexEx.Generated.Revision30`,
  `RexEx.Generated.Revision31`) and read-only upstream schema monitoring.
- Reusable offline Unix WebSocket conformance server, property/fuzz, overload,
  redaction, and server-restart test suites, plus opt-in live tests and
  runnable examples.
- Documented API stability boundaries (`docs/api-boundaries.md`), compatibility
  matrix (`docs/compatibility.md`), and HexDocs module groupings.
