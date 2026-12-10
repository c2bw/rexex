defmodule RexEx.Schema.Snapshot do
  @moduledoc false

  @max_bytes 2 * 1_048_576
  @max_depth 64

  def put_digest(data), do: Map.put(data, "digest", digest(Map.delete(data, "digest")))

  def read(path) do
    with {:ok, bytes} <- File.open(path, [:read, :binary], &IO.binread(&1, @max_bytes + 1)),
         true <- is_binary(bytes) and byte_size(bytes) <= @max_bytes,
         :ok <- nested(bytes, 0, false),
         {:ok,
          %{"format" => 1, "revision" => revision, "methods" => methods, "digest" => expected} =
            snapshot} <-
           JSON.decode(bytes),
         true <- revision in [30, 31] and is_map(methods) and map_size(methods) <= 2_048,
         true <- digest(Map.delete(snapshot, "digest")) == expected do
      {:ok, snapshot}
    else
      _invalid -> {:error, :invalid_snapshot_or_digest}
    end
  end

  def encode(data), do: data |> canonical() |> IO.iodata_to_binary()

  def write(path, data) do
    temp = path <> ".tmp-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)

    case File.write(temp, [encode(put_digest(data)), "\n"], [:exclusive]) do
      :ok ->
        try do
          File.rename(temp, path)
        after
          File.rm(temp)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp canonical(%{} = map) do
    fields =
      map
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, value} -> [JSON.encode!(key), ?:, canonical(value)] end)

    [?{, Enum.intersperse(fields, ?,), ?}]
  end

  defp canonical(list) when is_list(list),
    do: [?[, Enum.intersperse(Enum.map(list, &canonical/1), ?,), ?]]

  defp canonical(value), do: JSON.encode!(value)

  defp digest(data), do: :crypto.hash(:sha256, encode(data)) |> Base.encode16(case: :lower)

  defp nested(_bytes, depth, _quoted) when depth > @max_depth, do: {:error, :nesting_limit}
  defp nested(<<>>, _depth, _quoted), do: :ok
  defp nested(<<?\\, _escaped, rest::binary>>, depth, true), do: nested(rest, depth, true)
  defp nested(<<?", rest::binary>>, depth, quoted), do: nested(rest, depth, not quoted)

  defp nested(<<char, rest::binary>>, depth, false) when char in [?{, ?[],
    do: nested(rest, depth + 1, false)

  defp nested(<<char, rest::binary>>, depth, false) when char in [?}, ?]],
    do: nested(rest, depth - 1, false)

  defp nested(<<_byte, rest::binary>>, depth, quoted), do: nested(rest, depth, quoted)
end
