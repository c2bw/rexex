defmodule Mix.Tasks.Rex.Gen do
  use Mix.Task

  alias RexEx.Schema.{Generator, Snapshot}

  @shortdoc "Regenerates reviewed Rex bindings or checks the checked-in copies"

  @impl true
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [revision: :integer, check: :boolean])

    if rest != [] or invalid != [],
      do: Mix.raise("usage: mix rex.gen [--revision 30|31] [--check]")

    Mix.Task.run("loadpaths")

    for revision <- if(opts[:revision], do: [opts[:revision]], else: [30, 31]) do
      generate(revision, opts[:check] == true)
    end
  end

  defp generate(revision, check) when revision in [30, 31] do
    path = "lib/rex_ex/generated/revision_#{revision}.ex"

    with {:ok, %{"revision" => ^revision} = manifest} <-
           Snapshot.read("schema_snapshots/#{revision}/manifest.json"),
         {:ok, source} <- Generator.render(manifest) do
      case File.read(path) do
        {:ok, ^source} ->
          Mix.shell().info("#{path} is current")

        _different when check ->
          Mix.raise("#{path} is stale; run mix rex.gen --revision #{revision}")

        {:ok, existing} ->
          if String.starts_with?(existing, Generator.marker()),
            do: write(path, source),
            else: Mix.raise("refusing to overwrite handwritten #{path}")

        {:error, :enoent} ->
          write(path, source)

        {:error, reason} ->
          Mix.raise("cannot read #{path}: #{inspect(reason)}")
      end
    else
      error -> Mix.raise("cannot generate revision #{revision}: #{inspect(error)}")
    end
  end

  defp generate(revision, _check), do: Mix.raise("unsupported revision #{revision}")

  defp write(path, source) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, source)
    Mix.shell().info("wrote #{path}")
  end
end
