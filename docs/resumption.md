# Resumption

Set `resume: true` on a client to opt in to documented socket resumption.
The default keeps the v0.1 fresh reconnect behavior. Control and terminal
data use separate credentials and handshakes.

| Channel | Verified behavior after an abrupt socket interruption |
| --- | --- |
| Control | A valid reconnect token resumes the same Rex client and rotates the token. The control subscription sequence starts over and events during the interruption are lost. |
| Terminal data | While the control epoch stays open, the data owner resumes with the previous token and its consumed byte count. Rex returns the same channel nonce and continues the raw byte stream. |

RexEx treats every control reconnect as a new SDK epoch. It invalidates
subscriptions and local attachment leases, even when the server retained
the attachments. Subscribe again with a fresh view and reconcile from that
view. `RexEx.connection_status/1` reports the latest attempt as
`:fresh`, `:attempting`, `:resumed`, `:rejected`, or `:expired`.
Interrupted RPCs still report an ambiguous outcome and are never replayed.

For an interrupted data socket, each shared owner counts complete raw data
messages before they enter the subscriber queues. WebSocket fragments,
the binary welcome, and WebSocket control frames are outside that count.
Resumption requires the same channel nonce. Subscribers receive a
`:resumed` marker with the offset. Refusal, explicit nonrecoverable close,
control epoch loss, or overflow produces a stream loss notification.
A new subscription can open a fresh stream. The stream retains raw
terminal bytes, including ordinary escapes and in-band Rex metadata.

Both recovery paths use a bounded, single attempt per interruption.
Control tokens expire under a 60-second local window and rotate on the
server. Data uses the server-advertised grace period capped by the connection
budget. Credentials stay in process-owned memory, are redacted during
inspection, and are omitted from public metadata. The Unix socket and
containing directory must be trusted.

The opt-in release tests interrupt the actual Unix sockets against isolated
Rex 1.0.1 and verify identity, event loss, and data resumption during a
disposable terminal command. `RexEx.Terminals.stream/3` provides lazy
enumeration with cleanup on early halt.
