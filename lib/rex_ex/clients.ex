defmodule RexEx.Clients do
  @moduledoc "Reads metadata about Rex clients."

  alias RexEx.{Config, Domain, Error, Generated, Request, Target}

  # Leaves Rex time to report its own action timeout before the local deadline.
  @perform_grace 1_000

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

  @doc """
  Reopens the most recently closed undoable pane, window, or session for this
  client (`client.undo_close`). Returns a map with any of `"session_id"`,
  `"window_id"`, and `"block_id"`, or `{:error, %RexEx.Error{}}` (e.g.
  `not_found` when nothing can be undone).
  """
  @spec undo_close(RexEx.client()) :: {:ok, map()} | {:error, Error.t()}
  def undo_close(client) do
    client |> RexEx.call("client.undo_close", %{}) |> Domain.result_map()
  end

  @doc """
  Performs a configured or block action as this client (`client.action`).

  Options:
  - `:args` — optional JSON-object map of action arguments
  - `:session_id` — target session ID (attaches automatically when provided)
  - `:block_id` — target block ID (requires `:session_id`)
  - `:origin` — `"key"`, `"palette"`, or `"api"` (`"script"` is rejected)
  """
  @spec action(RexEx.client(), String.t(), keyword()) :: {:ok, term()} | {:error, Error.t()}
  def action(client, action_name, opts \\ [])

  def action(client, action_name, opts)
      when is_binary(action_name) and byte_size(action_name) > 0 and byte_size(action_name) <= 256 do
    fields = %{
      args: &Domain.object/1,
      session_id: &(is_binary(&1) and byte_size(&1) > 0),
      block_id: &(is_binary(&1) and byte_size(&1) > 0),
      origin: &(&1 in ["key", "palette", "api"])
    }

    with {:ok, params} <- Domain.params(opts, fields),
         :ok <- validate_block_requires_session(params) do
      payload = Map.put(params, "action", action_name)

      case Map.get(payload, "session_id") do
        sid when is_binary(sid) ->
          Domain.attached(client, sid, "client.action", payload)

        nil ->
          RexEx.call(client, "client.action", payload)
      end
    end
  end

  def action(_client, _action_name, _opts), do: Error.result(:invalid_options)

  @doc """
  Asks another connected Rex client to perform one of its advertised actions
  and waits for its reply (`client.perform`).

  Options: `:args` (map), `:session_id`, `:block_id`, `:origin`, `:timeout_ms`.

  `:timeout_ms` is the time Rex allows the other client. The local deadline is
  the client's `:timeout`, extended when needed to outlast `:timeout_ms` by one
  second.
  """
  @spec perform(RexEx.client(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def perform(client, client_id, action_name, opts \\ [])

  def perform(client, client_id, action_name, opts)
      when is_binary(client_id) and byte_size(client_id) > 0 and
             is_binary(action_name) and byte_size(action_name) > 0 and
             byte_size(action_name) <= 256 do
    fields = %{
      args: &Domain.object/1,
      session_id: &(is_binary(&1) and byte_size(&1) > 0),
      block_id: &(is_binary(&1) and byte_size(&1) > 0),
      origin: &Domain.string/1,
      timeout_ms: &(is_integer(&1) and &1 >= 0 and Config.valid_timeout?(&1 + @perform_grace))
    }

    entered = Request.now()

    with {:ok, params} <- Domain.params(opts, fields),
         {:ok, deadline} <- Request.deadline(client, nil, entered) do
      deadline = perform_deadline(deadline, entered, params["timeout_ms"])

      payload =
        params
        |> Map.put("client_id", client_id)
        |> Map.put("action", action_name)

      client
      |> RexEx.connection_call({:rpc, "client.perform", payload, nil}, deadline)
      |> Domain.result_map()
    end
  end

  def perform(_client, _client_id, _action_name, _opts), do: Error.result(:invalid_options)

  @doc """
  Answers an inbound `client_call_requested`, `client_perform_requested`, or
  `client_prompt_requested` event (`client.reply`).

  Provide exactly one of `result: value` or `error: %{code: binary, message: binary}`.
  """
  @spec reply(RexEx.client(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def reply(client, call_id, opts)
      when is_binary(call_id) and byte_size(call_id) > 0 and is_list(opts) do
    has_result = Keyword.has_key?(opts, :result)
    has_error = Keyword.has_key?(opts, :error)

    cond do
      has_result == has_error ->
        Error.result(:invalid_options)

      has_result and Keyword.keys(opts) == [:result] ->
        payload = %{"call_id" => call_id, "result" => Keyword.fetch!(opts, :result)}
        client |> RexEx.call("client.reply", payload) |> Domain.unit()

      has_error and Keyword.keys(opts) == [:error] ->
        case normalize_reply_error(Keyword.fetch!(opts, :error)) do
          {:ok, err_map} ->
            payload = %{"call_id" => call_id, "error" => err_map}
            client |> RexEx.call("client.reply", payload) |> Domain.unit()

          :error ->
            Error.result(:invalid_options)
        end

      true ->
        Error.result(:invalid_options)
    end
  end

  def reply(_client, _call_id, _opts), do: Error.result(:invalid_options)

  defp perform_deadline(deadline, entered, timeout) when is_integer(timeout) and timeout > 0,
    do: max(deadline, entered + timeout + @perform_grace)

  defp perform_deadline(deadline, _entered, _unset), do: deadline

  defp validate_block_requires_session(%{"block_id" => _, "session_id" => _}), do: :ok
  defp validate_block_requires_session(%{"block_id" => _}), do: Error.result(:invalid_options)
  defp validate_block_requires_session(_), do: :ok

  defp normalize_reply_error(%{code: code, message: message})
       when is_binary(code) and byte_size(code) > 0 and is_binary(message),
       do: {:ok, %{"code" => code, "message" => message}}

  defp normalize_reply_error(%{"code" => code, "message" => message})
       when is_binary(code) and byte_size(code) > 0 and is_binary(message),
       do: {:ok, %{"code" => code, "message" => message}}

  defp normalize_reply_error(_), do: :error
end
