defmodule RexEx.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/c2bw/rexex"

  def application, do: [mod: {RexEx.Application, []}, extra_applications: [:crypto]]

  def project do
    [
      app: :rex_ex,
      version: @version,
      elixir: "~> 1.18",
      description:
        "An Elixir/OTP SDK for the Rex server API over local Unix sockets (API revisions 30 and 31).",
      source_url: @source_url,
      homepage_url: @source_url,
      deps: [
        {:mint, "~> 1.11"},
        {:mint_web_socket, "~> 1.0.6"},
        {:telemetry, "~> 1.3", optional: true},
        {:ex_doc, "~> 0.40.5", only: :dev, runtime: false}
      ],
      package: [
        name: "rex_ex",
        licenses: ["MIT"],
        links: %{
          "GitHub" => @source_url,
          "Changelog" => "#{@source_url}/blob/main/CHANGELOG.md",
          "Rex server documentation" => "https://www.superlogical.com/rex/docs"
        },
        files:
          ~w(lib/rex_ex.ex lib/rex_ex docs examples test/fixtures/revision_31.json .formatter.exs mix.exs
                  README.md CHANGELOG.md CONTRIBUTING.md SECURITY.md LICENSE)
      ],
      docs: [
        main: "readme",
        source_ref: "v#{@version}",
        source_url: @source_url,
        extras: [
          "README.md",
          "docs/api-boundaries.md",
          "docs/architecture.md",
          "docs/protocol.md",
          "docs/conformance.md",
          "docs/compatibility.md",
          "docs/method-coverage.md",
          "docs/operations.md",
          "docs/resumption.md",
          "docs/fleet.md",
          "docs/forwarding.md",
          "docs/files.md",
          "docs/observability.md",
          "docs/schema-workflow.md",
          "docs/threat-model.md",
          "docs/migration.md",
          "docs/adr/0001-revision-negotiation.md",
          "docs/adr/0002-endpoint-trust.md",
          "CONTRIBUTING.md",
          "SECURITY.md",
          "CHANGELOG.md"
        ],
        groups_for_modules: [
          "Core Client": [
            RexEx,
            RexEx.Endpoint,
            RexEx.Error,
            RexEx.Capabilities,
            RexEx.Server
          ],
          "Composable Workflows": [
            RexEx.Workspace,
            RexEx.Exec,
            RexEx.Exec.Handle,
            RexEx.Exec.Result,
            RexEx.Events,
            RexEx.Event,
            RexEx.ProgramStatus
          ],
          "Workspaces & Terminals": [
            RexEx.Sessions,
            RexEx.Session,
            RexEx.Windows,
            RexEx.Window,
            RexEx.Blocks,
            RexEx.Layers,
            RexEx.Layout,
            RexEx.Target,
            RexEx.Targets,
            RexEx.Terminals,
            RexEx.Clients,
            RexEx.Hosts
          ],
          "Infrastructure (Linux)": [
            RexEx.Fleet,
            RexEx.Forwards,
            RexEx.Files
          ],
          "Schema & Generated Bindings": [
            RexEx.Schema,
            RexEx.Generated.Revision30,
            RexEx.Generated.Revision31
          ],
          Testing: [
            RexEx.Testing
          ]
        ]
      ]
    ]
  end
end
