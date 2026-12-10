defmodule Mix.Tasks.Rex.Schema.Diff do
  use Mix.Task

  alias RexEx.Schema.{Diff, Snapshot}

  @shortdoc "Reports semantic changes between two Rex schema manifests"

  @impl true
  def run(args) do
    {opts, rest, invalid} = OptionParser.parse(args, strict: [from: :string, to: :string])

    if rest != [] or invalid != [] or not (is_binary(opts[:from]) and is_binary(opts[:to])),
      do: Mix.raise("usage: mix rex.schema.diff --from REV_OR_PATH --to REV_OR_PATH")

    Mix.Task.run("loadpaths")

    with {:ok, before} <- Snapshot.read(path(opts[:from])),
         {:ok, following} <- Snapshot.read(path(opts[:to])) do
      Mix.shell().info(JSON.encode!(Diff.compare(before, following)))
    else
      _invalid -> Mix.raise("expected readable manifests with valid digests")
    end
  end

  defp path(revision) when revision in ["30", "31"],
    do: "schema_snapshots/#{revision}/manifest.json"

  defp path(path), do: path
end
