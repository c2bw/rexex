defmodule RexEx.Windows do
  @moduledoc "Window creation, focus, and close operations."

  import RexEx.Domain, only: [id: 1]
  alias RexEx.{Domain, Error, Generated, Layout, Target, Window}

  @doc "Creates a window with the given layout. Accepts optional label, focus and idempotency key."
  @spec create(RexEx.client(), String.t(), Layout.t(), keyword()) ::
          {:ok, Window.t()} | {:error, Error.t()}
  def create(client, session_id, layout, opts \\ []) do
    case create_scoped(client, session_id, layout, opts, []) do
      {:ok, window, _scope} -> {:ok, window}
      {:error, error, _partial} -> {:error, error}
      {:error, _error} = error -> error
    end
  end

  @doc false
  def create_scoped(client, session_id, layout, opts, call_opts)
      when id(session_id) and is_map(layout) do
    with {:ok, params} <-
           Domain.params(opts, %{
             window_label: &Domain.string/1,
             focus: &is_boolean/1,
             idempotency_key: &Domain.string/1
           }),
         {:ok, %{payload: result} = meta} <-
           Domain.attached(
             client,
             session_id,
             "session.new_window",
             Map.put(params, "layout", layout),
             Keyword.put(call_opts, :mode, :meta)
           ) do
      scope = Target.scope(client, meta)

      case Window.from_payload(session_id, result, scope) do
        {:ok, window} -> {:ok, window, scope}
        {:error, error} -> partial_window(error, result, scope)
      end
    end
  end

  def create_scoped(_client, _session_id, _layout, _opts, _call_opts),
    do: Error.result(:invalid_window)

  @doc "Makes the window active and returns the new session revision."
  @spec focus(RexEx.client(), String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def focus(client, session_id, window_id),
    do: operation(client, session_id, window_id, "session.focus_window")

  @doc """
  Closes the window and its blocks and returns the new session revision.
  Pass `undoable: true` to allow reopening via `RexEx.Clients.undo_close/1`.
  """
  @spec close(RexEx.client(), String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def close(client, session_id, window_id, opts \\ []) do
    with {:ok, extra} <- Domain.params(opts, %{undoable: &is_boolean/1}) do
      close_scoped(client, session_id, window_id, [], extra)
    end
  end

  @doc false
  def close_scoped(client, session_id, window_id, call_opts, extra \\ %{})

  def close_scoped(client, session_id, window_id, call_opts, extra)
      when id(session_id) and id(window_id) do
    params = Map.put(extra, "window_id", window_id)

    Domain.attached(
      client,
      session_id,
      "session.close_window",
      params,
      call_opts
    )
    |> Domain.revision()
  end

  def close_scoped(_client, _session_id, _window_id, _call_opts, _extra),
    do: Error.result(:invalid_window)

  @doc "Moves a window before another window, or to the end when the destination is nil."
  @spec move(RexEx.client(), String.t(), String.t(), String.t() | nil) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def move(client, session_id, window_id, before_window_id) do
    args = %{"session_id" => session_id, "window_id" => window_id}

    args =
      if is_nil(before_window_id),
        do: args,
        else: Map.put(args, "before_window_id", before_window_id)

    Generated.reviewed(client, "session.move_window", args) |> Domain.revision()
  end

  @doc "Sets a window label. An empty label restores the server's default."
  @spec set_label(RexEx.client(), String.t(), String.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def set_label(client, session_id, window_id, label) do
    args = %{"session_id" => session_id, "window_id" => window_id, "label" => label}
    Generated.reviewed(client, "session.set_window_label", args) |> Domain.revision()
  end

  @doc "Focuses the next or previous window. Pass false to stop at the edge."
  @spec cycle(RexEx.client(), String.t(), :next | :previous, boolean()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def cycle(client, sid, direction, wrap \\ true)

  def cycle(client, sid, direction, wrap) when id(sid) and direction in [:next, :previous] do
    method =
      if direction == :next,
        do: "session.focus_next_window",
        else: "session.focus_previous_window"

    Domain.revision(Generated.reviewed(client, method, %{"session_id" => sid, "wrap" => wrap}))
  end

  def cycle(_client, _sid, _direction, _wrap), do: Error.result(:invalid_window)

  @doc """
  Transfers a window to another session and returns both session revisions.
  Accepts optional `:before_window_id` and `:focus`. Rediscover targets from the
  destination session after a transfer.
  """
  @spec transfer(RexEx.client(), String.t(), String.t(), String.t(), keyword()) ::
          {:ok, %{source_revision: non_neg_integer(), destination_revision: non_neg_integer()}}
          | {:error, Error.t()}
  def transfer(client, sid, wid, destination, opts \\ [])

  def transfer(client, sid, wid, destination, opts)
      when id(sid) and id(wid) and id(destination) and sid != destination do
    with {:ok, args} <- Domain.params(opts, %{before_window_id: &id/1, focus: &is_boolean/1}) do
      args =
        Map.merge(args, %{"session_id" => sid, "window_id" => wid, "to_session_id" => destination})

      case Generated.reviewed(client, "session.transfer_window", args) do
        {:ok, %{"revision" => src, "to_revision" => dest}}
        when is_integer(src) and src >= 0 and is_integer(dest) and dest >= 0 ->
          {:ok, %{source_revision: src, destination_revision: dest}}

        {:ok, _invalid} ->
          Domain.invalid_response()

        {:error, _error} = error ->
          error
      end
    end
  end

  def transfer(_client, _sid, _wid, _destination, _opts), do: Error.result(:invalid_window)

  defp partial_window(error, %{"window_id" => id}, scope) when id(id),
    do: {:error, error, {:created_window, id, scope}}

  defp partial_window(error, _result, _scope), do: {:error, error}

  defp operation(client, session_id, window_id, method) when id(session_id) and id(window_id) do
    Domain.attached(client, session_id, method, %{"window_id" => window_id}) |> Domain.revision()
  end

  defp operation(_client, _session_id, _window_id, _method), do: Error.result(:invalid_window)
end
