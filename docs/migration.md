# Migration

Published releases start at 0.1.0. The 0.1.x releases keep public function
signatures. See the [changelog](../CHANGELOG.md) for behavior changes.

## Moving from unpublished builds

Earlier development builds used other version numbers, up to 0.3.1. Check
these points when moving from one of them to a published release.

- Clients offer revisions 30 through 31 by default. Pass `api_revision: 31`
  for an exact offer. The one-shot `RexEx.server_version/2` uses revision 31.
- `scope_targets` defaults to `true` for all clients. Targets carry their
  client and control epoch, and handle equality includes that scope. Compare
  the ID fields when only the protocol identifiers matter.
- Bind manually discovered IDs with `RexEx.Target.bind/3`, and again after a
  reconnect. Binding does not prove that the IDs exist. Regular clients can
  pass `scope_targets: false` to accept unscoped targets. Fleet clients always
  require scope.
- `:endpoint` accepts a `RexEx.Endpoint` and is mutually exclusive with
  `:socket`.
- Raw RPC does not validate method-specific payloads. Generated bindings do,
  and may return `:invalid_payload`, `:unsupported_capability`, or
  `:unsupported_revision`.
- With `resume: true`, direct stream subscribers can receive
  `{:resumed, %{offset: offset}}`. Control subscriptions still report a gap
  and need a new snapshot.
