defmodule RexEx.Schema.Diff do
  @moduledoc false

  def compare(before, following) do
    fields = ["methods", "events", "block_creators"]

    Enum.flat_map(fields, fn key ->
      compare_maps(Map.get(before, key, %{}), Map.get(following, key, %{}), [key])
    end)
  end

  defp compare_maps(before, following, path) do
    keys = (Map.keys(before) ++ Map.keys(following)) |> Enum.uniq() |> Enum.sort()

    Enum.flat_map(keys, fn key ->
      diff(Map.fetch(before, key), Map.fetch(following, key), [key | path])
    end)
  end

  defp diff({:ok, same}, {:ok, same}, _path), do: []
  defp diff(:error, {:ok, _value}, path), do: [change(path, "added", added?(path))]
  defp diff({:ok, _value}, :error, path), do: [change(path, "removed", true)]

  defp diff({:ok, %{} = before}, {:ok, %{} = following}, path),
    do: compare_maps(before, following, path)

  defp diff({:ok, before}, {:ok, following}, [kind | _rest] = path)
       when kind in ["required", "enum", "type"] do
    old = MapSet.new(List.wrap(before))
    new = MapSet.new(List.wrap(following))

    output? =
      match?(["methods", _method, "result" | _rest], Enum.reverse(path)) or
        List.last(path) == "events"

    breaking =
      if kind == "required" != output?,
        do: not MapSet.subset?(new, old),
        else: not MapSet.subset?(old, new)

    [change(path, "changed", breaking)]
  end

  defp diff({:ok, _before}, {:ok, _following}, path), do: [change(path, "changed", true)]

  defp added?([key | _]),
    do: key in ["required", "const", "minimum", "maximum", "additionalProperties"]

  defp change(path, change, breaking),
    do: %{path: Enum.reverse(path), change: change, potentially_breaking: breaking}
end
