# Compatibility policy

| Area | Support |
| --- | --- |
| Platform | Stable support is Linux x86_64. Hosted macOS 15 arm64 offline CI passed on Elixir 1.20.2 / OTP 29.0.4 (`:live` and `:linux_downloads` excluded). macOS live Rex integration, macOS download publication, macOS x86_64, and Linux arm64 remain unverified. |
| Runtime | Elixir 1.18 or later in the 1.x series and OTP 27 or later. Release checks cover Elixir 1.18.0 / OTP 27.0 and Elixir 1.20.2 / OTP 29.0.4. |
| Rex | Rex 1.0.1 over a local Unix socket, negotiated API revision 30 or 31. See the [operation verification report](method-coverage.md). |
| Experimental | Caller-managed bridge control, opt-in bridge data channels, and control/data resumption carry their documented limitations. Experimental APIs can change in a minor release. |

Patch releases aim to preserve public function signatures and document changes
to failure and ownership semantics. For client upgrades, see the
[migration guide](migration.md). Raw RPC availability follows the selected
server catalog. RexEx makes explicit compatibility claims only for tested
server versions, revisions, platforms and operations.

## macOS verification

Superlogical ships a Mac app with a bundled Rex server, and its developer
settings can show the local API endpoint. For testing, use the absolute
Unix socket path of an authorized isolated instance. An explicit `:socket`
or Unix endpoint in `REX_SERVER` is required on macOS. SDK discovery uses
`/run/user/<uid>/rex/server.sock` on Linux.
[Superlogical downloads](https://www.superlogical.com/rex/download),
[local API settings](https://www.superlogical.com/rex/docs/reference/mac-settings).

OTP supports filesystem Unix sockets. Apple's XNU socket pathname field
holds 104 bytes, so the real local WebSocket fixture uses a short private
directory under `/private/tmp` on Darwin. The macOS offline job runs the
same handshake, framing, and lifecycle fixtures as Linux. Hosted CI on
`macos-15-arm64` (Elixir 1.20.2 / OTP 29.0.4) passed `mix compile --warnings-as-errors`,
`mix test --exclude live` (`:live` and `:linux_downloads` excluded), and
`mix rex.gen --check`. A real Rex integration run on an authorized Mac remains
pending.
[OTP Unix addresses](https://www.erlang.org/doc/apps/kernel/inet.html#t:local_address/0),
[Apple's Unix socket header](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/sys/un.h).

Effective UID discovery uses `/proc/self/status` on Linux and the fixed
`/usr/bin/id -u` utility on macOS. Download publication remains Linux-only
because macOS ACLs can grant write access independently of the POSIX mode
bits checked by the current destination validator. The shared staging tests
still check no-overwrite publication and cleanup of staged files.
[Apple's effective UID guidance](https://developer.apple.com/library/archive/documentation/OpenSource/Conceptual/ShellScripting/ShellScriptSecurity/ShellScriptSecurity.html),
[Apple's filesystem permissions model](https://developer.apple.com/library/archive/documentation/Security/Conceptual/AuthenticationAndAuthorizationGuide/Permissions/Permissions.html).

For the macOS live gate, use only a Rex instance with private disposable
state and configuration. Run the opt-in suite with `REXEX_SOCKET` set to its
endpoint. Add a second authorized instance for the fleet case. Record the
Rex build, negotiated revisions, architecture, and Apple OS version. Linux
arm64 and macOS x86_64 remain unverified.
