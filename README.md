# RexEx [![Hex Version](https://img.shields.io/hexpm/v/rex_ex.svg)](https://hex.pm/packages/rex_ex) [![Hex Docs](https://img.shields.io/badge/docs-hexpm-blue.svg)](https://hexdocs.pm/rex_ex/)

RexEx is an Elixir/OTP SDK for the Rex server API. It communicates directly
with Rex over HTTP/1.1 WebSockets on a local Unix-domain socket and negotiates
API revisions 30 and 31.

Unofficial SDK for [Rex](https://www.superlogical.com/rex) by [Superlogical](https://www.superlogical.com/)

## Installation

Add `rex_ex` to your list of dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:rex_ex, "~> 0.1.0"}
  ]
end
```

RexEx requires Elixir 1.18+ and Erlang/OTP 27+. Package documentation is
published on [HexDocs](https://hexdocs.pm/rex_ex) and
[Hex](https://hex.pm/packages/rex_ex). See the
[compatibility policy](docs/compatibility.md) for verified runtimes and
endpoints.

## Quickstart

Pass the server's absolute Unix socket path as `:socket`. Run
`rex --autostart=false server status` to inspect a running personal server; if
it reports a `unix://` URI, pass its path component.

```elixir
{:ok, client} = RexEx.start_link(socket: "/path/to/rex server.sock")

try do
  :ok = RexEx.await_ready(client)
  {:ok, version} = RexEx.Server.version(client)
  IO.inspect(version)

  {:ok, result} =
    RexEx.Exec.run(client, ["/bin/sh", "-c", "printf 'hello from RexEx\\n'"], timeout: 5_000)

  IO.puts("exit=#{result.exit_code} cleanup=#{inspect(result.cleanup)} output=#{result.output}")
after
  RexEx.stop(client)
end
```

You can supervise clients in an application supervision tree as
`{RexEx, socket: path}` (use a custom child spec ID when supervising multiple
clients). Each client owns its sockets and session attachment state. Explicit
`:socket` or `:endpoint` takes precedence over a local Unix `REX_SERVER`; when
neither is set on Linux, RexEx uses the personal-server socket path.

## Capabilities

- **Direct execution (`RexEx.Exec`)**: runs `[program | args]` directly with
  `shell: "none"` and `exit_on_completion: false`, providing exit status,
  monotonic deadlines, bounded output snapshots with explicit truncation flags,
  Ctrl+C interrupts, cancellation, and bounded teardown that reports cleanup
  status in `result.cleanup`. Forced caller termination (`Process.exit(pid, :kill)`
  or VM crash) bypasses `after` blocks and can leave disposable Rex sessions
  running on the server.
- **Composable workspaces (`RexEx.Workspace`)**: wraps session lifecycle with
  `open/2` (`:owned`), `attach/2` (`:borrowed`), bracketed `with_session/3`,
  `split/4`, `new_window/3`, `focus/2`, `events/2`, `close/2`, and explicit
  `destroy/2`. As with `RexEx.Exec.run/3`, forced caller termination can bypass
  teardown and leave disposable sessions on Rex.
- **Sessions, windows, blocks, and layouts**: `RexEx.Sessions`,
  `RexEx.Windows`, `RexEx.Blocks`, `RexEx.Layers`, `RexEx.Layout`,
  `RexEx.Targets`, `RexEx.Clients`, and `RexEx.Hosts`.
- **Terminals and status**: `RexEx.Terminals` (input, literal paste, physical
  keys, Ctrl+C interrupts, snapshots, blob reads, output/exit waits, process
  metadata, and resume records) and `RexEx.ProgramStatus` (OSC 7501 status
  records and event reducer). `write_line/3` sends terminal input to a running
  shell; use `RexEx.Exec` for direct subprocess execution.
- **Bounded events (`RexEx.Events`, `RexEx.Event`)**: lazy acknowledged
  `RexEx.Events.stream/2` and `subscribe_session/3` with snapshot watermarks,
  typed `%RexEx.Event{}` decoding, and explicit `{:gap, error}` signaling on
  loss.
- **Raw RPC escape hatches**: `RexEx.call/4` and `RexEx.Blocks.call_method/4`
  call documented Rex methods directly under the negotiated revision.
  `:outcome_unknown` means a sent request may have executed; RexEx never
  replays ambiguous mutations automatically.
- **Linux infrastructure**: `RexEx.Fleet` (multi-client supervision by binary
  alias), `RexEx.Forwards` (owned loopback TCP forwarding via native tunnel
  blocks), and `RexEx.Files` (bounded single-file downloads with atomic
  no-overwrite publication).

Experimental APIs (raw terminal byte streaming, opt-in control/data resumption,
and caller-managed Unix bridges) are documented in
[API boundaries](docs/api-boundaries.md). Native remote transport, reverse
forwarding, and file uploads are deferred.

## Examples

Run the included examples against an explicit isolated Rex socket (each creates
and cleans up its own disposable session):

```sh
export REXEX_SOCKET='/path/to/rex server.sock'
mix run examples/smoke.exs
mix run examples/concurrent_tasks.exs
mix run examples/composable_workflow.exs
```

With a second isolated server in `REXEX_SECOND_SOCKET`, run the two-server
infrastructure demo:

```sh
mix run examples/infrastructure.exs
```

## Compatibility

| Platform and runtime | Rex version | Wire revision | Transport | Verification evidence |
| --- | --- | --- | --- | --- |
| Linux x86_64, Elixir 1.20.2 / OTP 29.0.4 | 1.0.1 | 30 and 31 | Unix WebSocket | Offline CI plus live control/terminal operations, event/data resumption, fleet, forwarding, and downloads |
| Linux x86_64, Elixir 1.18.0 / OTP 27.0 | 1.0.1 | 30 and 31 | Unix WebSocket | Same offline CI and live suite on the minimum runtime |
| macOS 15 arm64, Elixir 1.20.2 / OTP 29.0.4 | Unverified | 30 and 31 (offline fixtures) | Unix WebSocket (explicit `:socket` required) | Hosted offline CI passed (`:live` and Linux-only `:linux_downloads` excluded); live Rex integration and download publication unverified |

Linux arm64 and macOS x86_64 are unverified. By default RexEx offers revisions
30 and 31; pin one with `:api_revision` when you need a fixed contract.

## Development and checks

```sh
mix format --check-formatted
mix compile --warnings-as-errors
mix rex.gen --check
mix test --exclude live
mix docs --warnings-as-errors
mix hex.build
REXEX_LIVE=1 REXEX_SOCKET='/path/to/isolated/rex server.sock' mix test --only live
```

Live tests create disposable workspaces on the specified server; see the
isolated server setup in [docs/protocol.md](docs/protocol.md).

## Documentation

- [API boundaries and stability tiers](docs/api-boundaries.md)
- [Architecture and ownership](docs/architecture.md)
- [Compatibility policy](docs/compatibility.md)
- [Protocol notes](docs/protocol.md) and [method coverage](docs/method-coverage.md)
- [Conformance and schema monitoring](docs/conformance.md) and [schema workflow](docs/schema-workflow.md)
- [Fleets](docs/fleet.md), [forwarding](docs/forwarding.md), [downloads](docs/files.md), [resumption](docs/resumption.md), and [observability](docs/observability.md)
- [Revision negotiation ADR](docs/adr/0001-revision-negotiation.md), [endpoint trust ADR](docs/adr/0002-endpoint-trust.md), and [threat model](docs/threat-model.md)

## License

Licensed under the MIT License. See the repository's `LICENSE` file.
