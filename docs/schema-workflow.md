# Schema workflow

The committed manifests contain a synthetic structural subset of the native
Rex 1.0.1 catalog. The inventory stores method identifiers, creator names,
and supported flavors. Selected bindings retain reviewed schema structure.
The manifests omit server identities, environment data, examples containing
user data, and upstream prose. The catalog was identical on revision 30 and
31 against Rex 1.0.1. That finding does not establish parity across releases.

Generate and verify bindings from a checkout:

```sh
mix rex.gen
mix rex.gen --check
mix rex.schema.diff --from 30 --to 31
```

A new native capture requires a caller-selected local server and a new
destination directory. Use an isolated server or one you have permission to
inspect. Review captured examples and redistribution terms before keeping a
capture in source control.

```sh
mix rex.schema.fetch --socket "$REXEX_SOCKET" --revision 31 --out /tmp/rex-schema-review
mix rex.schema.diff --from 31 --to /tmp/rex-schema-review/manifest.json
```

The digest is SHA-256 of canonical JSON with sorted object keys and the
digest field omitted. The fetch writes through a staging directory. Normal
compilation uses existing generated files and makes no live schema call.
Files with the generator header can be regenerated; handwritten sources
are separate.

The generator uses explicitly selected descriptors and accepts objects,
arrays, scalar types, nullable unions, enums, constants, and numeric or
collection bounds. It evaluates local JSON Pointer references within a
bounded resource budget. Unknown validation keywords, unsupported schemas,
and generated name collisions fail review. Output payloads retain unknown
extensions. The diff marks potentially breaking changes for manual review.

R1 expanded the reviewed binding set on both pinned revisions. The
rectangle arguments for `session.new_layer`, `session.resize_layer`, and
`session.float_block` keep the documented four-number array branch of the
native union. RexEx's typed API accepts a tuple and emits that array. The
raw escape hatch can send the native legacy object shape. The reviewed
routing kind for an operation records how RexEx validates and attaches
before sending the request.
