defmodule RexEx.Clients do
  @moduledoc "Reads metadata about Rex clients."

  alias RexEx.{Domain, Error, Generated, Target}

  @doc "Lists Rex clients. Optional filters include `:session_id` and a list of `:kinds`."
  @spec list(RexEx.client(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def list(client, opts \\ []) do
    with {:ok, args} <-
           Domain.params(opts, %{kinds: &Domain.strings/1, session_id: &Domain.string/1}) do
      Generated.reviewed(client, "client.list", args) |> Domain.result_map()
    end
  end

  @doc "Returns metadata and any advertised actions of a specific Rex client."
  @spec inspect(RexEx.client(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def inspect(client, id),
    do: Generated.reviewed(client, "client.inspect", %{"client_id" => id}) |> Domain.result_map()

  @doc "Reads the sending client's effective key bindings and configuration diagnostics."
  @spec keymap(RexEx.client()) :: {:ok, map()} | {:error, Error.t()}
  def keymap(client) do
    case Generated.reviewed(client, "client.keymap", %{}) do
      {:ok, %{"bindings" => bindings, "diagnostics" => diagnostics, "config" => config} = value}
      when is_list(bindings) and is_list(diagnostics) and is_map(config) ->
        {:ok, value}

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  @doc "Changes the label of the sending control client. An empty label clears it."
  @spec set_label(RexEx.client(), String.t()) :: :ok | {:error, Error.t()}
  def set_label(client, label) when is_binary(label) do
    if Domain.string(label) do
      trimmed = String.trim(label)

      if byte_size(trimmed) <= 64 and not Regex.match?(~r/\p{Cc}/u, trimmed),
        do: Domain.unit(Generated.reviewed(client, "client.set_label", %{"label" => trimmed})),
        else: Error.result(:invalid_label)
    else
      Error.result(:invalid_label)
    end
  end

  def set_label(_client, _label), do: Error.result(:invalid_label)

  @typedoc "A physical key event. All listed wire fields are required."
  @type key_event :: %{
          required(String.t()) => String.t() | integer() | boolean()
        }

  @doc """
  Routes a physical key event through the sending Rex client's key bindings.
  Provide the string-keyed Rex event fields `"key"`, `"action"`, `"mods"`,
  `"consumed_mods"`, `"text"`, `"unshifted_codepoint"` and `"composing"`.
  Optional `:prefix` lists the preceding keys of a completed binding sequence.
  Returns Rex's `handled` flag. This flag does not report program completion.
  """
  @spec key(RexEx.client(), Target.t(), key_event(), keyword()) ::
          {:ok, boolean()} | {:error, Error.t()}
  def key(client, target, key, opts \\ [])

  def key(client, %Target{session_id: sid, block_id: bid} = target, key, opts)
      when is_binary(sid) and sid != "" and is_binary(bid) and bid != "" do
    with {:ok, args} <- Domain.params(opts, %{prefix: &Domain.strings/1}) do
      args = Map.merge(args, %{"key" => key, "session_id" => sid, "block_id" => bid})

      case Generated.reviewed(client, "client.key", args, target) do
        {:ok, %{"handled" => handled}} when is_boolean(handled) -> {:ok, handled}
        {:ok, _other} -> Domain.invalid_response()
        {:error, _error} = error -> error
      end
    end
  end

  def key(_client, _target, _key, _opts), do: Error.result(:invalid_target)
end
