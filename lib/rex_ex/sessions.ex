defmodule RexEx.Sessions do
  @moduledoc "Creates, inspects, attaches to, and closes Rex sessions."

  import RexEx.Domain, only: [id: 1]
  alias RexEx.{Domain, Error, Generated, Session, Target, Window}

  @typedoc "The attachment snapshot and its event watermark."
  @type attachment :: %{client_id: String.t(), view: map(), event_seq: non_neg_integer()}

  @doc "Lists sessions in server order. Results contain a string `session_id`."
  @spec list(RexEx.client()) :: {:ok, [map()]} | {:error, Error.t()}
  def list(client) do
    case RexEx.call(client, "session.list") do
      {:ok, %{"sessions" => nil}} ->
        {:ok, []}

      {:ok, %{"sessions" => sessions}} when is_list(sessions) ->
        if Enum.all?(sessions, &valid_summary?/1),
          do: {:ok, sessions},
          else: Domain.invalid_response()

      {:ok, _other} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  @doc """
  Creates a session with optional `:label`, `:layout` for one initial window,
  `:initial_windows` (wire window maps), or `:idempotency_key`.

  The returned session includes each initial window's block targets. A call
  interrupted after sending can leave a session on the server. An invalid
  initial-window result includes the returned session ID in the error reason
  when Rex supplied it.
  """
  @spec create(RexEx.client(), keyword()) :: {:ok, Session.t()} | {:error, Error.t()}
  def create(client, opts \\ []) do
    case create_scoped(client, opts, nil) do
      {:ok, session, _scope} -> {:ok, session}
      {:error, error, _partial} -> {:error, error}
      {:error, _error} = error -> error
    end
  end

  @doc false
  def create_scoped(client, opts, deadline) do
    fields = %{
      label: &Domain.string/1,
      layout: &Domain.object/1,
      initial_windows: &(is_list(&1) and Enum.all?(&1, fn window -> Domain.object(window) end)),
      idempotency_key: &Domain.string/1
    }

    with {:ok, params} <- Domain.params(opts, fields),
         {:ok, params} <- create_params(params),
         {:ok, %{payload: response} = meta} <-
           RexEx.connection_call(
             client,
             {:rpc, "session.create", params, nil, :meta, nil},
             deadline
           ) do
      scope = Target.scope(client, meta)

      case created_session(response, scope) do
        {:ok, session} ->
          {:ok, session, scope}

        {:error, %Error{reason: {:invalid_initial_windows, id}} = error} ->
          {:error, error, {:created_session, id, scope}}

        {:error, _error} = error ->
          error
      end
    end
  end

  @doc "Attaches to a session and returns its current view and event watermark."
  @spec attach(RexEx.client(), String.t()) :: {:ok, attachment()} | {:error, Error.t()}
  def attach(client, session_id) when id(session_id) do
    with {:ok, attachment, _scope} <- attach_scoped(client, session_id) do
      {:ok, attachment}
    end
  end

  def attach(_client, _session_id), do: Error.result(:invalid_session_id)

  @doc false
  def attach_scoped(client, session_id) when id(session_id) do
    case RexEx.connection_call(client, {:attach, session_id, :meta, nil}) do
      {:ok, %{payload: %{"client_id" => id, "view" => view}, seq: seq} = meta} ->
        {:ok, %{client_id: id, view: view, event_seq: seq}, Target.scope(client, meta)}

      {:error, _error} = error ->
        error
    end
  end

  def attach_scoped(_client, _session_id), do: Error.result(:invalid_session_id)

  @doc """
  Detaches this Rex client from the session. All users of this SDK client share
  its attachment. Discard session subscriptions before detaching. A later
  operation that requires attachment can attach again.
  """
  @spec detach(RexEx.client(), String.t()) :: :ok | {:error, Error.t()}
  def detach(client, sid) when id(sid),
    do: Domain.unit(Generated.reviewed(client, "session.detach", %{"session_id" => sid}))

  def detach(_client, _sid), do: Error.result(:invalid_session_id)

  @doc "Returns the session snapshot, including its revision and any windows."
  @spec view(RexEx.client(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def view(client, session_id), do: view_scoped(client, session_id, [])

  @doc false
  def view_scoped(client, session_id, call_opts) when id(session_id) do
    case Domain.attached(client, session_id, "session.view", %{}, call_opts) do
      {:ok, %{"session_id" => ^session_id, "revision" => rev} = value}
      when is_integer(rev) and rev >= 0 ->
        {:ok, value}

      {:ok, _other} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  def view_scoped(_client, _session_id, _call_opts), do: Error.result(:invalid_session_id)

  @doc """
  Destroys the specified session and its blocks.
  Pass `undoable: true` to allow reopening via `RexEx.Clients.undo_close/1`.
  """
  @spec destroy(RexEx.client(), String.t(), keyword()) :: :ok | {:error, Error.t()}
  def destroy(client, session_id, opts \\ []) do
    with {:ok, extra} <- Domain.params(opts, %{undoable: &is_boolean/1}) do
      destroy_scoped(client, session_id, [], extra)
    end
  end

  @doc false
  def destroy_scoped(client, session_id, call_opts, extra \\ %{})

  def destroy_scoped(client, session_id, call_opts, extra) when id(session_id) do
    case Domain.attached(client, session_id, "session.destroy", extra, call_opts) do
      {:ok, %{} = value} when map_size(value) == 0 -> :ok
      {:ok, _other} -> Domain.invalid_response()
      {:error, _error} = error -> error
    end
  end

  def destroy_scoped(_client, _session_id, _call_opts, _extra),
    do: Error.result(:invalid_session_id)

  @doc "Lists attached and detached blocks in a session."
  @spec blocks(RexEx.client(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def blocks(client, session_id),
    do:
      Generated.reviewed(client, "session.list_blocks", %{"session_id" => session_id})
      |> Domain.result_map()

  @doc "Lists the clients attached to a session."
  @spec clients(RexEx.client(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def clients(client, session_id),
    do:
      Generated.reviewed(client, "session.list_clients", %{"session_id" => session_id})
      |> Domain.result_map()

  @doc "Moves a session before another session, or to the end when the destination is nil."
  @spec move(RexEx.client(), String.t(), String.t() | nil) :: :ok | {:error, Error.t()}
  def move(client, sid, before \\ nil)

  def move(client, sid, before)
      when id(sid) and (is_nil(before) or id(before)) and sid != before do
    args = %{"session_id" => sid, "before_session_id" => before}
    Domain.unit(Generated.reviewed(client, "session.move", args))
  end

  def move(_client, _sid, _before), do: Error.result(:invalid_session_id)

  @doc "Sets a session label. An empty label restores the server's default."
  @spec set_label(RexEx.client(), String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def set_label(client, session_id, label),
    do:
      Generated.reviewed(client, "session.set_label", %{
        "session_id" => session_id,
        "label" => label
      })
      |> Domain.revision()

  defp create_params(%{"layout" => _layout, "initial_windows" => _windows}),
    do: Error.result(:invalid_options)

  defp create_params(%{"layout" => layout} = params) do
    {:ok, params |> Map.delete("layout") |> Map.put("initial_windows", [%{"layout" => layout}])}
  end

  defp create_params(params), do: {:ok, params}

  defp valid_summary?(%{"session_id" => id}) when id(id), do: true
  defp valid_summary?(_summary), do: false

  defp created_session(%{"session_id" => id} = data, scope) when id(id) do
    windows = data["initial_windows"]
    windows = if is_nil(windows), do: [], else: windows

    case initial_windows(id, windows, scope, []) do
      {:ok, windows} ->
        {:ok, %Session{id: id, initial_windows: windows, data: data}}

      {:error, _error} ->
        Error.result(:invalid_response, {:invalid_initial_windows, id}, :server_replied)
    end
  end

  defp created_session(_result, _scope), do: Domain.invalid_response()

  defp initial_windows(_session_id, [], _scope, acc), do: {:ok, Enum.reverse(acc)}

  defp initial_windows(id, [window | rest], scope, acc) do
    with {:ok, window} <- Window.from_payload(id, window, scope) do
      initial_windows(id, rest, scope, [window | acc])
    end
  end

  defp initial_windows(_id, _invalid, _scope, _acc), do: Domain.invalid_response()
end
