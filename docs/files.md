# Single-file downloads

Native download publication is supported on Linux. macOS destinations
require an ACL-aware validation policy before they can be enabled.

`RexEx.Files.download/5` downloads one explicitly named absolute path through
an attached terminal on a Unix client or a bridge opened with `data: true`. The source path is resolved by Rex
on the server machine and is subject to that account's permissions. The
SDK sends a literal path and supplies no glob or recursion option.
The destination is on the SDK machine.

The terminal's native `download_begin` RPC allocates a ticket for
`rex.data.bytes.v1`. The client accepts completion after an empty binary
message and normal close. It bounds advertised and received bytes, the
number of concurrent transfers, and read deadlines. `:timeout` covers the
whole download, and a transfer that receives no data for two seconds ends
with `:timeout` earlier. That idle limit is fixed. A changed byte count,
mismatching optional SHA-256, incomplete close, or write error aborts the
download. The returned SHA-256 describes observed bytes. The SDK verifies
content against an external digest only when the caller provides one.

The destination's ancestors must be directories controlled by the local
account or root. The SDK rejects symlinks and untrusted writable directories.
The root-owned sticky temporary directory is allowed as an ancestor of a
trusted directory. Use a private destination directory for sensitive
files. The guard assumes the local account and root are trusted.

Staging uses an exclusive 0600 file in a private directory on the
destination filesystem. After transfer, flush and validation, an atomic
hard link publishes the file only if no entry exists at the requested
path. Filesystems without a suitable hard-link operation fail closed.
Failures clean up the staging paths. Cancellation before publication
removes the staging file after the current bounded setup or data read
window. A completed atomic publication remains committed. An abruptly
terminated VM can leave a private staging directory.

Uploads remain deferred. The terminal upload RPC pastes the received
file's location into the running terminal. The filesystem block's upload
schema describes replacing existing files and provides no no-overwrite
option. RexEx exposes neither workflow as a convenience upload.

Downloads over a caller-managed bridge are experimental and require
`RexEx.Endpoint.bridge/3` with `data: true`. Control-only bridges return
`:unsupported_capability`. See the [endpoint ADR](adr/0002-endpoint-trust.md).
