# RexEx project guide

Read [docs/architecture.md](docs/architecture.md) and
[docs/api-boundaries.md](docs/api-boundaries.md) before changing the SDK.
[docs/protocol.md](docs/protocol.md) records the revision 31 contract and the
evidence behind it.

- Linux is the supported platform for implementation, testing, and releases.
- Keep RexEx an Elixir/OTP library with direct protocol communication. The Rex
  CLI is useful for read-only discovery and optional integration setup.
- Prefer the target server's `/llms.txt` and `/api/help` over the historical
  revision 18 TypeScript SDK for wire behavior. Preserve wire keys and IDs as
  binaries. Keep unused protocol features out of the public interface.
- Pair changes with ExUnit tests. Keep offline checks deterministic and live checks
  opt-in with an explicit socket. Run `mix format --check-formatted`,
  `mix compile --warnings-as-errors` and `mix test --exclude live`.
- Never automatically replay an ambiguous request. Keep session, attachment and
  subscription ownership explicit when implementing the supervised client.
- Use isolated temporary state for integration servers. Keep local paths,
  identities, tokens and terminal content out of fixtures and logs. Existing
  Rex sessions and configuration require explicit permission to modify.
- Publishing, pushing and releasing require explicit authorization.

## Milestones

These milestones predate publication. Their 0.2.0 and 0.3.0 packages were
internal and shipped together as the first Hex release, 0.1.0. See
[CHANGELOG.md](CHANGELOG.md) for published versions.

- [x] M0. Pin API revision 31 and prove direct transport with a read-only
  `server.version` call. Verified against Rex 1.0.1 on Linux x86_64 with
  Elixir 1.20.2 and Erlang/OTP 29.0.4. The offline fixture targets the same
  revision.
- [x] M1. Build the caller-owned OTP client, configuration and failure handling.
- [x] M2. Add verified workspace and terminal control.
- [x] M3. Add bounded events, terminal activity and waits.
- [x] M4. Prepare the 0.1.0 package, documentation and CI. The offline and live
  suites passed on both Linux runtime pairs in README. The hosted Linux CI
  jobs still need a run.
- [x] M5. Verify revisions 30 and 31 against isolated Rex 1.0.1, negotiate
  the configured range, and expose live catalog provenance.
- [x] M6. Add pinned structural manifests, offline generation and semantic
  diffs. The developer capture task uses native discovery on an explicit Unix socket.
- [x] M7. Classify the native method inventory and verify expanded control
  helpers on both selected wire revisions.
- [x] M8. Verify opt-in control and terminal-data resumption. Control event
  loss still requires a new snapshot. Data subscriptions remain experimental.
- [x] M9. Add opt-in asynchronous telemetry, resource stats and a synthetic
  Linux benchmark baseline.
- [x] M10. Prepare the 0.2.0 package and run the local Linux release gate.
- [x] M11. Record the endpoint threat model and verify a local identity gate
  for experimental caller-managed bridges. Native remote support is deferred.
- [x] M12. Supervise independent fleet clients, scope pane targets to the
  originating client/epoch, and verify two isolated Linux Rex servers.
- [x] M13. Verify owned native loopback forwarding and half-close on
  revisions 30 and 31. Reverse forwarding is deferred.
- [x] M14. Verify native bounded single-file downloads on both revisions.
  Upload is deferred because the native contracts can replace files or paste paths.
- [x] M15. Prepare and verify the scoped 0.3.0 Linux package and two-local-server
  demo. No authorized native remote environment was available.
