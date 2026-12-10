# ADR 0001. Negotiate the verified revision range

RexEx offers API revisions 30 through 31 by default. Callers can pin revision
30 or 31 with `:api_revision`. The control handshake rejects a selection
outside the offer. The one-shot v0.1 probe continues to request revision 31.

Rex 1.0.1 build `fd6318a2a8b1aeb29f554dc25d55aaaa8febbdb0` advertised
revision 31 and accepted exact offers for 30 and 31 on an isolated Linux
Unix socket. Offering both selected 31. An unsupported exact offer received
close status 1008 with the documented no-common-revision reason. An independent
Rex build whose newest revision is 30 has yet to be verified.

Native `help.all` reported 82 control methods and four block creators on
both connections. Its payload was identical at revisions 30 and 31. The result
describes the server's catalog. When using an older wire revision, its
presence or absence is insufficient to guarantee availability. RexEx
reports that scope and continues to expose raw RPC under the verified
handshake. Optional welcome features are separate from named methods, and
data subprotocols remain unknown if the handshake supplies no inventory.

Discovery reads `server.status` and `help.all` within one connection lease.
It never inherits descriptors or server identities across epochs. Public
capability values are snapshots and callers can acquire a fresh one.
