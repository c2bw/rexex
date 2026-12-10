# Observability

`RexEx.stats/1` returns the control phase, epoch, revision, request and readiness
counts, subscriptions, stream owners, and a mailbox depth sample. Fetch it
as needed without configuring a metrics dependency.

Applications can include the optional Telemetry dependency and start a client
with `telemetry: true`. Attach an exported handler with
`:telemetry.attach/4` or `:telemetry.attach_many/4`.

| Event | Measurements | Metadata |
| --- | --- | --- |
| `[:rex_ex, :connection, :dial]` | `duration` in microseconds | `outcome` |
| `[:rex_ex, :connection, :ready]` | `epoch` | `revision`, `resume` |
| `[:rex_ex, :connection, :disconnected]` | `pending` | `had_socket` |
| `[:rex_ex, :rpc, :stop]` | `duration` in microseconds, `pending` | `operation`, `outcome` |
| `[:rex_ex, :event, :loss]` | `subscriptions` | `reason` |
| `[:rex_ex, :stream, :opened]`, `[:rex_ex, :stream, :loss]`, `[:rex_ex, :stream, :overflow]` | `subscriptions` | none |

A per-client worker invokes handlers. A slow handler delays that worker and
may cause dropped telemetry when its mailbox reaches the 256-message water
mark, plus concurrent sends. It cannot stall socket processing. Handler
payloads omit endpoints, identities, RPC names and bodies, tokens, and
terminal content. Telemetry is best effort. Use SDK outcomes and loss messages
for application correctness.

## Synthetic baseline

`mix run bench/synthetic.exs` runs the in-process synthetic peer, reconnects,
and bounded terminal delivery separately from CI. It reports client RPC
latency, sampled control mailbox depth, process count and VM memory.
The terminal workload offers alternating 12,002 and 53,534 byte chunks
(including split UTF-8 bytes), with one consuming and one deliberately stalled
subscriber per logical stream.

Local run on Linux x86_64, Intel Xeon Gold 5118, 24 online schedulers, Elixir
1.20.2 / OTP 29.0.4. Each RPC row runs 1,000 successful synthetic requests.

| In-flight callers | RPC/s | p50 µs | p95 µs | Sampled peak control mailbox |
| --- | --- | --- | --- | --- |
| 1 | 24,563 | 17 | 39 | 0 |
| 10 | 37,533 | 151 | 288 | 5 |
| 100 | 40,886 | 2,259 | 2,584 | 10 |

Ten reconnects completed with zero pending requests. Four stalled subscribers
were evicted during 1,000 chunk deliveries. The final VM sample was 116
processes and 61,380,464 bytes. These measurements describe the synthetic
workload and include task and sampling overhead.
