defmodule RexEx.Destination do
  @moduledoc false

  alias RexEx.{Error, Platform}

  def validate(path) do
    with :ok <- path?(path),
         {:ok, uid} <- Platform.download_uid(),
         :ok <- directory(Path.dirname(path), uid),
         {:error, :enoent} <- File.lstat(path) do
      :ok
    else
      {:ok, %File.Stat{}} ->
        Error.result(:destination_exists)

      {:error, :unsupported_platform} ->
        Error.result(:unsupported_platform, :download_destination)

      {:error, %Error{}} = error ->
        error

      {:error, reason} ->
        Error.result(:destination_failed, reason)
    end
  end

  def path?(<<"/", rest::binary>> = path) when byte_size(rest) > 0 and byte_size(path) <= 4_096 do
    if String.valid?(path) and :binary.match(path, <<0>>) == :nomatch and
         not String.ends_with?(path, "/") and
         not Enum.any?(Path.split(path), &(&1 in [".", ".."])) do
      :ok
    else
      Error.result(:invalid_path)
    end
  end

  def path?(_path), do: Error.result(:invalid_path)

  def stage(destination, fun, authorize_publish) do
    dir =
      Path.join(
        Path.dirname(destination),
        ".rexex-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)
      )

    file = Path.join(dir, "download")

    case File.mkdir(dir) do
      :ok ->
        try do
          with :ok <- File.chmod(dir, 0o700),
               {:ok, io} <- File.open(file, [:raw, :binary, :write, :exclusive]) do
            result =
              try do
                with :ok <- File.chmod(file, 0o600),
                     {:ok, _data} = done <- fun.(io),
                     :ok <- :file.sync(io),
                     do: done
              after
                File.close(io)
              end

            with {:ok, payload} <- result, :ok <- authorize_publish.() do
              case File.ln(file, destination) do
                :ok -> {:ok, payload}
                {:error, :eexist} -> Error.result(:destination_exists)
                {:error, reason} -> Error.result(:destination_failed, reason)
              end
            end
          end
        after
          File.rm(file)
          File.rmdir(dir)
        end

      {:error, reason} ->
        Error.result(:destination_failed, reason)
    end
    |> tag()
  end

  defp tag({:error, reason}) when is_atom(reason), do: Error.result(:destination_failed, reason)
  defp tag(result), do: result

  defp directory(path, uid) do
    case Path.split(path) do
      ["/" | rest] -> validate_dirs("/", rest, uid)
      _relative -> Error.result(:unsafe_destination)
    end
  end

  defp validate_dirs(path, rest, uid) do
    with {:ok, %File.Stat{type: :directory, uid: owner, mode: mode}} <- File.lstat(path),
         true <- owner in [0, uid],
         true <- safe_writers?(owner, mode, rest) do
      case rest do
        [] -> :ok
        [next | remaining] -> validate_dirs(Path.join(path, next), remaining, uid)
      end
    else
      _unsafe -> Error.result(:unsafe_destination)
    end
  end

  defp safe_writers?(owner, mode, rest) do
    import Bitwise
    (mode &&& 0o022) == 0 or (rest != [] and owner == 0 and (mode &&& 0o1000) != 0)
  end
end
