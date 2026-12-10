defmodule Mix.Tasks.Rex.Schema.Fetch do
  use Mix.Task

  alias RexEx.{Server, Schema.Snapshot}

  @shortdoc "Captures the native catalog from an explicitly selected Unix socket"

  @impl true
  def run(args) do
    {opts, rest, invalid} =
      OptionParser.parse(args, strict: [socket: :string, revision: :integer, out: :string])

    unless rest == [] and invalid == [] and is_binary(opts[:socket]) and
             opts[:revision] in [30, 31] and is_binary(opts[:out]) do
      Mix.raise("usage: mix rex.schema.fetch --socket PATH --revision 30|31 --out NEW_DIRECTORY")
    end

    Mix.Task.run("app.start")

    with {:ok, client} <- RexEx.start_link(socket: opts[:socket], api_revision: opts[:revision]) do
      try do
        with :ok <- RexEx.await_ready(client),
             {:ok, version} <- Server.version(client),
             {:ok, caps} <- Server.capabilities(client),
             true <- caps.introspection != :unavailable do
          save(opts[:out], manifest(caps, version))
        else
          _unavailable -> Mix.raise("Rex native schema acquisition failed")
        end
      after
        RexEx.stop(client)
      end
    else
      _error -> Mix.raise("invalid local client configuration")
    end
  end

  defp manifest(caps, version) do
    methods =
      Map.new(caps.methods, fn {name, method} ->
        args = method["args_schema"] || method["input_schema"]
        kind = if method["args_schema"], do: "block", else: "control"

        {name,
         compact(%{
           "kind" => kind,
           "args" => args,
           "result" => method["output_schema"],
           "constraints" => method["validation_notes"],
           "request_example" => method["request_example"],
           "response_example" => method["response_example"]
         })}
      end)

    %{
      "format" => 1,
      "revision" => caps.revision,
      "server_version" => version["rex_version"],
      "source" => "live:help.all",
      "catalog_scope" => Atom.to_string(caps.introspection),
      "methods" => methods,
      "events" => %{},
      "block_creators" =>
        Map.new(caps.block_creators, fn {name, creator} -> {name, creator["flavors"]} end)
    }
  end

  defp compact(map), do: Map.reject(map, fn {_key, value} -> is_nil(value) end)

  defp save(path, data) do
    staging =
      path <> ".staging-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)

    File.mkdir_p!(Path.dirname(path))
    File.mkdir!(staging)
    File.chmod!(staging, 0o700)

    try do
      with {:error, :enoent} <- File.lstat(path),
           :ok <- Snapshot.write(Path.join(staging, "manifest.json"), data),
           {:ok, _snapshot} <- Snapshot.read(Path.join(staging, "manifest.json")),
           :ok <- File.rename(staging, path) do
        Mix.shell().info("wrote #{path}/manifest.json")
      else
        _failure -> Mix.raise("schema capture failed validation or destination already exists")
      end
    after
      File.rm_rf(staging)
    end
  end
end
