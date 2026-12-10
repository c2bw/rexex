# Protocol conformance and schema monitoring

## Reusable test server

`test/support/conformance_server_helper.exs` (`RexEx.Test.ConformanceServer`)
wraps the isolated Unix WebSocket fixture (`RexEx.Test.ControlServer`) with a
scripted RPC/event/fault handler. `test/conformance_test.exs` exercises
revisions 30 and 31 over the real `Mint` / `Mint.WebSocket` Unix transport,
covering negotiation, out-of-order RPC correlation, UTF-8 preservation, server
error outcomes, `Exec`/`Workspace`/`Events.stream` explicit gaps, and scoped
target invalidation across reconnect. No server implementation ships in the
SDK runtime.

Define shared fixture scenarios for negotiation on revisions 30 and 31,
UTF-8 fragmentation, typed validation, pending request ordering, deadlines
before and after send, snapshots and gaps, ownership on reconnect, single-use
data tickets, file EOF and forwarding half-close. A conformance run should
report evidence per method and revision. Keep a separate opt-in live adapter
for behaviors that rely on a real server's authorization or timing.

## Upstream schema monitoring

`.github/workflows/schema-monitor.yml` provides manual, read-only upstream
schema monitoring (`contents: read`). It verifies the checked-in manifests with
`mix rex.gen --check` and, when supplied a pinned Linux x86_64 Rex archive URL
and SHA-256 digest, runs an isolated disposable Rex server, captures revisions
30 and 31 with `mix rex.schema.fetch`, diffs them with `mix rex.schema.diff`,
and uploads the JSON diff report as a review artifact. Binding generation,
snapshot updates, and publishing remain explicit human-reviewed changes.
