# Migration

## From 0.2.0 to 0.3.0

Existing `:socket` and `REX_SERVER` behavior is preserved. `:endpoint` accepts
an explicit `RexEx.Endpoint` and is mutually exclusive with `:socket`.
Fleet-created block targets carry their originating client and epoch.
Manually discovered IDs on a fleet client require
`RexEx.Target.bind/3` before using high-level block or terminal helpers.
Direct clients still accept the original unscoped target struct.

Forward handles belong to the opening process. Their listener and relay
lifetimes are local. Cleanup of the detached Rex block can be ambiguous
after loss, and should be reconciled on the original verified server.
Downloads always use no-overwrite publication.

## From 0.1.0 to 0.2.0

Existing Unix socket options, client handles, workspace helpers, and event
delivery tuples remain available. The supervised client now offers revisions
30 through 31 by default. Pass `api_revision: 31` to preserve the original
exact offer. The one-shot `RexEx.server_version/2` still uses revision 31.

`RexEx.await_ready/2` reports a verified negotiation incompatibility as
`:unsupported_revision`. Raw RPC remains available and does not validate
method-specific payloads. The generated bindings validate their reviewed
input schemas and may return `:invalid_payload`, `:unsupported_capability`,
or `:unsupported_revision`. `RexEx.Schema.describe/2` labels an older
connection's server-wide catalog as such.

Enable `resume: true` explicitly. Control subscriptions still receive a gap
and must acquire a new snapshot. The experimental raw data subscriber can
emit `{:resumed, %{offset: offset}}` after a successful data-only resume.
Callers that receive stream messages directly should handle this message
when enabling resume. The default continues to report stream loss on a break.

## v0.3.1 target ownership

Targets returned from session creation, window creation, pane splits and
forwards carry client and control-epoch scope for regular and fleet clients.
Handle equality now includes scope. Compare the ID fields explicitly when
the application needs to compare protocol identifiers.

Rediscover resources and use `RexEx.Target.bind/3` after reconnecting.
The function binds IDs to the current epoch and does not prove that the IDs
exist. Fleet clients and regular clients configured with
`scope_targets: true` require scoped targets. Regular clients still accept
legacy manually constructed targets by default. A future minor release can
make strict scope the regular-client default once callers have migrated.
Session/window APIs accepting raw IDs and the raw RPC escape hatch leave
identity validation to the caller.
