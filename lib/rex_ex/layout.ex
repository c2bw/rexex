defmodule RexEx.Layout do
  @moduledoc "Builders for the revision 31 window layout tree."

  alias RexEx.Domain

  @type t :: map()

  @doc """
  Builds a terminal block.

  Accepts `:label`, `:cwd`, `:shell`, `:command` (program and argument strings),
  `:env` (map of variable names to strings, numbers, `nil`, or `false`),
  `:path_prepend` (list of directory strings), and `:exit_on_completion`.
  Use `shell: "none"` to run a specified command directly. Invalid options
  raise `ArgumentError`.
  """
  @spec terminal(keyword()) :: t()
  def terminal(opts \\ []) do
    params =
      params!(opts, %{
        label: &Domain.string/1,
        cwd: &Domain.string/1,
        shell: &Domain.string/1,
        command: &(Domain.strings(&1) and &1 != []),
        env: &valid_env?/1,
        path_prepend: &Domain.strings/1,
        exit_on_completion: &is_boolean/1
      })

    {label, params} = Map.pop(params, "label")
    {exit, params} = Map.pop(params, "exit_on_completion")

    params =
      if is_boolean(exit), do: Map.put(params, "exit", %{"on_completion" => exit}), else: params

    block = %{"flavor" => "com.superlogical.terminal.shell"}
    block = if label, do: Map.put(block, "label", label), else: block
    block = if map_size(params) > 0, do: Map.put(block, "options", params), else: block
    %{"block" => block}
  end

  @doc """
  Builds a generic block layout node for any discovered block creator `flavor`.

  Accepts optional `:label` (string) and `:options` (string-keyed map). Invalid
  arguments raise `ArgumentError`.
  """
  @spec block(String.t(), keyword()) :: t()
  def block(flavor, opts \\ []) when is_binary(flavor) and byte_size(flavor) > 0 do
    params = params!(opts, %{label: &Domain.string/1, options: &Domain.object/1})
    node = %{"flavor" => flavor}
    node = if params["label"], do: Map.put(node, "label", params["label"]), else: node
    node = if params["options"], do: Map.put(node, "options", params["options"]), else: node
    %{"block" => node}
  end

  @doc "Splits a layout into left and right children. An optional ratio sizes the first child."
  @spec horizontal(t(), t(), keyword()) :: t()
  def horizontal(left, right, opts \\ []), do: split("horizontal", left, right, opts)

  @doc "Splits a layout into top and bottom children. An optional ratio sizes the first child."
  @spec vertical(t(), t(), keyword()) :: t()
  def vertical(top, bottom, opts \\ []), do: split("vertical", top, bottom, opts)

  defp split(direction, before, following, opts) when is_map(before) and is_map(following) do
    params = params!(opts, %{ratio: &(is_number(&1) and &1 > 0 and &1 < 1)})

    %{
      "split" =>
        Map.merge(params, %{"direction" => direction, "before" => before, "after" => following})
    }
  end

  defp split(_direction, _before, _following, _opts),
    do: raise(ArgumentError, "layout children must be maps")

  defp params!(opts, fields) do
    case Domain.params(opts, fields) do
      {:ok, params} -> params
      {:error, _error} -> raise ArgumentError, "invalid Rex layout options"
    end
  end

  defp valid_env?(env) when is_map(env) and not is_struct(env) do
    Enum.all?(env, fn {key, value} ->
      Domain.string(key) and key != "" and valid_env_value?(value)
    end)
  end

  defp valid_env?(_other), do: false

  defp valid_env_value?(value) when is_binary(value), do: String.valid?(value)
  defp valid_env_value?(value) when is_number(value), do: true
  defp valid_env_value?(nil), do: true
  defp valid_env_value?(false), do: true
  defp valid_env_value?(_other), do: false
end
