# Public API boundaries and contracts

RexEx divides its modules into **stable**, **experimental**, **generated**, and
**internal** boundaries so callers know what is safe to rely on in `0.1.0`.

## Stability tiers

| Tier | Modules / functions | Guarantee |
| --- | --- | --- |
| **Stable Core** | `RexEx`, `RexEx.Error`, `RexEx.Endpoint` (`unix/1`, `parse/1`), `RexEx.Capabilities`, `RexEx.Server`, `RexEx.Sessions`, `RexEx.Session`, `RexEx.Windows`, `RexEx.Window`, `RexEx.Blocks`, `RexEx.Layers`, `RexEx.Layout`, `RexEx.Target`, `RexEx.Targets`, `RexEx.Clients`, `RexEx.Hosts` | Public signatures, struct fields, and error outcomes follow documented contracts. Raw RPC escape hatches (`RexEx.call/4`, `RexEx.Blocks.call_method/4`) are permanently preserved. |
| **Stable Composable APIs** | `RexEx.Workspace`, `RexEx.Exec`, `RexEx.Exec.Handle`, `RexEx.Exec.Result`, `RexEx.Events`, `RexEx.Event`, `RexEx.Terminals` (excluding raw data streaming), `RexEx.ProgramStatus`, `RexEx.Testing` | Built on the stable core with explicit ownership, monotonic deadlines, bounded buffers, and explicit gap signaling. |
| **Stable Linux Infrastructure** | `RexEx.Fleet`, `RexEx.Forwards`, `RexEx.Files` | Explicit ownership and bounded memory. `RexEx.Files` atomic no-overwrite publication is Linux-only pending verified Darwin filesystem ACL policy. |
| **Experimental** | `RexEx.Terminals.subscribe_stream/3`, `stream/3`, `ack_stream/2`, `unsubscribe_stream/1`; `RexEx.Exec.stream/2`; `RexEx.Endpoint.bridge/3` (with opt-in `data: true`); `resume: true` client option | Verified against isolated Rex 1.0.1 with documented caveats, but retained as experimental for `0.1.x` (raw byte streams expose opaque Ghostty snapshots/in-band metadata without a public parser, resumption depends on server grace windows, bridge data channels require a caller-authenticated private Unix socket, and macOS live transport is unverified). |
| **Low-level Generated & Discovery** | `RexEx.Schema`, `RexEx.Generated.Revision30`, `RexEx.Generated.Revision31` | Generated from reviewed revision manifests. Prefer the typed facade modules or `RexEx.call/4` for application code. |
| **Internal (`@moduledoc false`)** | All modules marked `@moduledoc false` (transport, control connection, protocol codecs, request admission, supervision, subscription/stream/wait/forward/fleet internals, schema internals, secret/platform/destination helpers) | Private implementation details; may change or be removed without notice. |

## Cross-cutting contracts

### Deadlines and timeouts
- Every RPC and wait uses a single monotonic deadline computed on entry.
- The deadline covers admission, mailbox wait, transport send, and server reply.
- Expired or cancelled calls are rejected before sending whenever possible and
  never leave leaked timers or pending table entries.

### Error outcomes and no-replay policy
- `%RexEx.Error{outcome: :not_sent}` guarantees the request did not reach the
  transport send path.
- `%RexEx.Error{outcome: :outcome_unknown}` means the request reached the send
  path before a timeout or disconnect; Rex may have executed it.
- `%RexEx.Error{outcome: :server_replied}` means Rex returned an error response
  or an unexpected response shape.
- RexEx **never** automatically replays an ambiguous mutation.

### Ownership and target scoping
- Each `RexEx.start_link/1` returns a caller-owned supervisor PID. Stopping the
  client closes its sockets and local resources without destroying user-created
  Rex sessions.
- Targets returned by RexEx carry their originating client and connection epoch
  (`%RexEx.Target{scope: ...}`). Strict target scoping (`scope_targets: true`)
  is enabled by default; cross-client, stale-epoch, or unscoped targets fail
  locally with `:foreign_target`, `:connection_changed`, or `:unscoped_target`
  before sending. Use `RexEx.Target.bind/3` to explicitly bind raw IDs to the
  current epoch, pass `scope_targets: false` for legacy unscoped targets, or
  use `RexEx.call/4` for raw RPCs.
- `RexEx.Workspace.open/2` creates an `:owned` workspace (destroyed by
  `Workspace.close/2`); `RexEx.Workspace.attach/2` creates a `:borrowed`
  workspace (`Workspace.close/2` releases the local handle without destroying
  the user session; use `Workspace.destroy/2` for explicit destruction).
- `RexEx.Workspace.with_session/3` and `RexEx.Exec.run/3` own only the
  disposable session or window they create, attempt bounded cleanup, and report
  cleanup errors explicitly rather than silently discarding them.
- `RexEx.Events.stream/2` and `RexEx.Events.subscribe/2` monitor subscriber
  processes, bound credit/buffer/bytes, and emit an explicit gap on loss.
