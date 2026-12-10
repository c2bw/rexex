# Contributing to RexEx

Pair runtime behavior changes with deterministic ExUnit tests. Keep wire
contracts tied to the Rex server's documented or independently verified API
for the selected revision. Keep behavior specific to the SDK in the public
API or OTP runtime and changes to generated bindings in the schema workflow.

Run the local checks from a checkout.

```sh
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
mix rex.gen --check
mix test --exclude live
mix docs --warnings-as-errors
mix hex.build
```

See [operations](docs/operations.md) for running live tests with an
explicitly authorized, isolated Rex instance and the
[schema workflow](docs/schema-workflow.md) for updating captures.
Keep credentials, personal paths, terminal output, and server state out
of fixtures. Send vulnerability reports through the [security policy](SECURITY.md).
