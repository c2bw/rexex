defmodule RexEx.Workspace do
  @moduledoc """
  Composable handle for an owned or borrowed Rex session workspace.

  - `open/2` and `with_session/3` create an **owned** workspace (`ownership: :owned`).
    `close/2` destroys an owned session on its originating connection epoch.
  - `attach/2` wraps an existing user session as a **borrowed** workspace
    (`ownership: :borrowed`) populated from the verified attachment snapshot.
    `close/2` releases the local handle without destroying the session. Use
    `destroy/2` to explicitly destroy a session.

  Every handle is bound to its originating client and connection epoch in
  `:scope` so stale handles after reconnect cannot mutate or destroy sessions.
  """

  alias RexEx.{
    Blocks,
    Config,
    Domain,
    Error,
    Events,
    Layout,
    Request,
    Session,
    Sessions,
    Target,
    Window,
    Windows
  }

  @default_cleanup_timeout 2_000

  @enforce_keys [:client, :session_id, :ownership]
  defstruct [:client, :session_id, :ownership, :session, :active_target, :scope, windows: []]

  @type ownership :: :owned | :borrowed

  @type t :: %__MODULE__{
          client: RexEx.client(),
          session_id: String.t(),
          ownership: ownership(),
          session: Session.t() | nil,
          windows: [Window.t()],
          active_target: Target.t() | nil,
          scope: Target.scope() | nil
        }

  @doc """
  Creates a new Rex session and wraps it in an owned `%RexEx.Workspace{}`.

  Accepts the same options as `RexEx.Sessions.create/2` plus optional
  `:cleanup_timeout` (default 2,000 ms). When neither `:layout` nor
  `:initial_windows` is provided, defaults to a single `RexEx.Layout.terminal/0`
  window.

  If Rex creates a fresh session (no `:idempotency_key`) but returns a
  malformed initial-windows payload, `open/2` attempts bounded cleanup of that
  verified owned session and preserves both errors if cleanup also fails. When
  `:idempotency_key` is set, `open/2` does not destroy the returned session
  automatically because it may predate the call.
  """
  @spec open(RexEx.client(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def open(client, opts \\ [])

  def open(client, opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      {cleanup_timeout, create_opts} =
        Keyword.pop(opts, :cleanup_timeout, @default_cleanup_timeout)

      if Config.valid_timeout?(cleanup_timeout) do
        idempotent? = Keyword.has_key?(create_opts, :idempotency_key)

        create_opts =
          if not Keyword.has_key?(create_opts, :layout) and
               not Keyword.has_key?(create_opts, :initial_windows) do
            Keyword.put(create_opts, :layout, Layout.terminal())
          else
            create_opts
          end

        case Sessions.create_scoped(client, create_opts, nil) do
          {:ok, %Session{id: sid, initial_windows: windows} = session, scope} ->
            {:ok,
             %__MODULE__{
               client: client,
               session_id: sid,
               ownership: :owned,
               session: session,
               windows: windows,
               active_target: first_target(windows),
               scope: scope
             }}

          {:error, original_err, {:created_session, sid, scope}} ->
            if idempotent? do
              {:error, original_err}
            else
              reconcile_partial_session(client, sid, scope, original_err, cleanup_timeout)
            end

          {:error, _error} = error ->
            error
        end
      else
        Error.result(:invalid_options)
      end
    else
      Error.result(:invalid_options)
    end
  end

  def open(_client, _opts), do: Error.result(:invalid_options)

  @doc """
  Opens a disposable owned workspace, passes it to `fun`, and attempts bounded
  cleanup (`:cleanup_timeout`, default 2,000 ms) after `fun` finishes.

  Returns `fun.(workspace)` when cleanup succeeds. If cleanup fails after `fun`
  returns normally, returns
  `{:error, %RexEx.Error{kind: :cleanup_failed, reason: %{result: value, cleanup_error: error}}}`
  preserving both the result and the cleanup error. Exceptions raised by `fun`
  propagate after attempting cleanup.
  """
  @spec with_session(RexEx.client(), keyword(), (t() -> result)) :: result | {:error, Error.t()}
        when result: term()
  def with_session(client, opts \\ [], fun)

  def with_session(client, opts, fun) when is_list(opts) and is_function(fun, 1) do
    if Keyword.keyword?(opts) do
      cleanup_timeout = Keyword.get(opts, :cleanup_timeout, @default_cleanup_timeout)

      if Config.valid_timeout?(cleanup_timeout) do
        with {:ok, workspace} <- open(client, opts) do
          run_with_cleanup(workspace, fun, cleanup_timeout)
        end
      else
        Error.result(:invalid_options)
      end
    else
      Error.result(:invalid_options)
    end
  end

  def with_session(_client, _opts, _fun), do: Error.result(:invalid_options)

  @doc """
  Attaches to an existing session and returns a **borrowed** workspace handle
  (`ownership: :borrowed`) populated from the verified attachment view snapshot,
  along with the raw attachment metadata.

  Calling `close/2` on a borrowed workspace releases the handle locally without
  destroying the session.
  """
  @spec attach(RexEx.client(), String.t()) ::
          {:ok, t(), Sessions.attachment()} | {:error, Error.t()}
  def attach(client, session_id) do
    with {:ok, %{view: view} = attachment, scope} <- Sessions.attach_scoped(client, session_id) do
      {windows, active_target} = parse_view(session_id, view, scope)

      {:ok,
       %__MODULE__{
         client: client,
         session_id: session_id,
         ownership: :borrowed,
         windows: windows,
         active_target: active_target,
         scope: scope
       }, attachment}
    end
  end

  @doc "Returns all known block targets in the workspace."
  @spec targets(t()) :: [Target.t()]
  def targets(%__MODULE__{windows: windows, active_target: active}) do
    listed = Enum.flat_map(windows, & &1.blocks)

    if active && not Enum.any?(listed, &(&1.block_id == active.block_id)) do
      listed ++ [active]
    else
      listed
    end
  end

  @doc "Returns the workspace's active target or its first known block target."
  @spec primary_target(t()) :: {:ok, Target.t()} | {:error, Error.t()}
  def primary_target(%__MODULE__{active_target: %Target{} = target}), do: {:ok, target}

  def primary_target(%__MODULE__{windows: windows}) do
    case first_target(windows) do
      %Target{} = target -> {:ok, target}
      nil -> Error.result(:invalid_target)
    end
  end

  @doc "Looks up a scoped `%RexEx.Target{}` by `block_id` in the workspace."
  @spec target(t(), String.t()) :: {:ok, Target.t()} | {:error, Error.t()}
  def target(%__MODULE__{} = workspace, block_id)
      when is_binary(block_id) and byte_size(block_id) > 0 do
    case Enum.find(targets(workspace), &(&1.block_id == block_id)) do
      %Target{} = found -> {:ok, found}
      nil -> Error.result(:invalid_target)
    end
  end

  def target(_workspace, _block_id), do: Error.result(:invalid_target)

  @doc """
  Splits beside the active target (or `:anchor` in `opts`) and returns
  `{:ok, updated_workspace, new_targets}`.

  Remaining options are forwarded to `RexEx.Blocks.split/5`.
  """
  @spec split(t(), :horizontal | :vertical, Layout.t(), keyword()) ::
          {:ok, t(), [Target.t()]} | {:error, Error.t()}
  def split(workspace, direction, layout, opts \\ [])

  def split(%__MODULE__{client: client} = workspace, direction, layout, opts)
      when is_list(opts) do
    if Keyword.keyword?(opts) do
      {anchor_opt, split_opts} = Keyword.pop(opts, :anchor)

      with {:ok, call_opts} <- workspace_call_opts(workspace, nil),
           {:ok, anchor} <- resolve_anchor(workspace, anchor_opt),
           :ok <- check_target_epoch(anchor, call_opts),
           {:ok, %{blocks: blocks}} <- Blocks.split(client, anchor, direction, layout, split_opts) do
        windows = append_blocks(workspace.windows, anchor, blocks)
        focus? = Keyword.get(split_opts, :focus, true)
        active = if focus? and blocks != [], do: hd(blocks), else: workspace.active_target
        {:ok, %{workspace | windows: windows, active_target: active}, blocks}
      end
    else
      Error.result(:invalid_options)
    end
  end

  def split(_workspace, _direction, _layout, _opts), do: Error.result(:invalid_options)

  @doc """
  Creates a new window in the workspace and returns `{:ok, updated_workspace, window}`.
  Bound to the workspace's originating connection epoch.
  """
  @spec new_window(t(), Layout.t(), keyword()) :: {:ok, t(), Window.t()} | {:error, Error.t()}
  def new_window(%__MODULE__{client: client, session_id: sid} = workspace, layout, opts \\ []) do
    with {:ok, call_opts} <- workspace_call_opts(workspace, nil),
         {:ok, window, _scope} <- Windows.create_scoped(client, sid, layout, opts, call_opts) do
      focus? = Keyword.keyword?(opts) and Keyword.get(opts, :focus, true)

      active =
        if focus? and window.blocks != [], do: hd(window.blocks), else: workspace.active_target

      {:ok, %{workspace | windows: workspace.windows ++ [window], active_target: active}, window}
    else
      {:error, error, _partial} -> {:error, error}
      {:error, _error} = error -> error
    end
  end

  @doc "Focuses `target` in the workspace and updates `:active_target`."
  @spec focus(t(), Target.t()) :: {:ok, t()} | {:error, Error.t()}
  def focus(
        %__MODULE__{client: client, session_id: sid} = workspace,
        %Target{session_id: sid} = target
      ) do
    with {:ok, call_opts} <- workspace_call_opts(workspace, nil),
         :ok <- check_target_epoch(target, call_opts),
         {:ok, _rev} <- Blocks.focus(client, target) do
      {:ok, %{workspace | active_target: target}}
    end
  end

  def focus(%__MODULE__{}, _target), do: Error.result(:invalid_target)

  @doc "Fetches the current session view snapshot on the workspace's bound epoch."
  @spec view(t()) :: {:ok, map()} | {:error, Error.t()}
  def view(%__MODULE__{client: client, session_id: sid} = workspace) do
    with {:ok, call_opts} <- workspace_call_opts(workspace, nil) do
      Sessions.view_scoped(client, sid, call_opts)
    end
  end

  @doc "Sets the workspace session label on the workspace's bound epoch."
  @spec set_label(t(), String.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def set_label(%__MODULE__{client: client, session_id: sid} = workspace, label) do
    if Domain.string(label) do
      with {:ok, call_opts} <- workspace_call_opts(workspace, nil) do
        Domain.attached(client, sid, "session.set_label", %{"label" => label}, call_opts)
        |> Domain.revision()
      end
    else
      Error.result(:invalid_input)
    end
  end

  @doc "Returns a lazy acknowledged event stream scoped to this workspace's session and bound epoch."
  @spec events(t(), keyword()) :: Enumerable.t()
  def events(%__MODULE__{client: client, session_id: sid} = workspace, opts \\ []) do
    if Keyword.keyword?(opts) do
      stream_opts = Keyword.put(opts, :session_id, sid)

      case workspace_call_opts(workspace, nil) do
        {:ok, call_opts} ->
          Events.stream_scoped(client, Keyword.get(call_opts, :epoch), stream_opts)

        {:error, _error} = error ->
          Stream.resource(
            fn -> :once end,
            fn
              :once -> {[error], :done}
              :done -> {:halt, :done}
            end,
            fn _ -> :ok end
          )
      end
    else
      Events.stream(client, opts)
    end
  end

  @doc """
  Closes the workspace handle.

  - For `:owned` workspaces (created by `open/2`), destroys the Rex session on
    the bound connection epoch within `:timeout` (default 2,000 ms).
  - For `:borrowed` workspaces (created by `attach/2`), releases the local
    handle without destroying the existing user session. Use `destroy/2` to
    explicitly destroy a borrowed session.
  """
  @spec close(t(), keyword()) :: :ok | {:error, Error.t()}
  def close(workspace, opts \\ [])

  def close(%__MODULE__{ownership: :borrowed}, opts) do
    with {:ok, _params} <- Domain.params(opts, %{timeout: &Config.valid_timeout?/1}) do
      :ok
    end
  end

  def close(%__MODULE__{ownership: :owned} = workspace, opts), do: destroy(workspace, opts)
  def close(_workspace, _opts), do: Error.result(:invalid_options)

  @doc """
  Explicitly destroys the workspace's Rex session and all of its blocks on the
  workspace's bound client and connection epoch.

  Accepts `:timeout` in milliseconds (default 2,000). Rejects stale handles
  from a previous epoch locally with `:connection_changed`.
  """
  @spec destroy(t(), keyword()) :: :ok | {:error, Error.t()}
  def destroy(workspace, opts \\ [])

  def destroy(%__MODULE__{client: client, session_id: sid} = workspace, opts) do
    with {:ok, params} <- Domain.params(opts, %{timeout: &Config.valid_timeout?/1}),
         timeout = Map.get(params, "timeout", @default_cleanup_timeout),
         deadline = Request.now() + timeout,
         {:ok, call_opts} <- workspace_call_opts(workspace, deadline) do
      Sessions.destroy_scoped(client, sid, call_opts)
    end
  end

  def destroy(_workspace, _opts), do: Error.result(:invalid_options)

  defp run_with_cleanup(workspace, fun, cleanup_timeout) do
    result =
      try do
        {:ok, fun.(workspace)}
      catch
        kind, reason ->
          _ = close(workspace, timeout: cleanup_timeout)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case result do
      {:ok, value} ->
        case close(workspace, timeout: cleanup_timeout) do
          :ok ->
            value

          {:error, cleanup_err} ->
            Error.result(
              :cleanup_failed,
              %{result: value, cleanup_error: cleanup_err},
              cleanup_err.outcome
            )
        end
    end
  end

  defp reconcile_partial_session(client, sid, scope, original_err, cleanup_timeout) do
    deadline = Request.now() + cleanup_timeout

    case scope_to_call_opts(client, scope, deadline) do
      {:ok, opts} ->
        case Sessions.destroy_scoped(client, sid, opts) do
          :ok ->
            {:error, original_err}

          {:error, cleanup_err} ->
            Error.result(
              :cleanup_failed,
              %{operation_error: original_err, cleanup_error: cleanup_err},
              original_err.outcome
            )
        end

      {:error, cleanup_err} ->
        Error.result(
          :cleanup_failed,
          %{operation_error: original_err, cleanup_error: cleanup_err},
          original_err.outcome
        )
    end
  end

  defp scope_to_call_opts(client, {client, {conn, epoch} = lease}, deadline)
       when is_pid(conn) and is_integer(epoch) and epoch > 0 do
    {:ok, [epoch: lease, deadline: deadline]}
  end

  defp scope_to_call_opts(_client, {_other, _lease}, _deadline),
    do: Error.result(:foreign_target)

  defp scope_to_call_opts(_client, _invalid, _deadline),
    do: Error.result(:invalid_target)

  defp check_target_epoch(%Target{scope: {_client, lease}}, call_opts) do
    case Keyword.get(call_opts, :epoch) do
      nil -> :ok
      ^lease -> :ok
      _other -> Error.result(:connection_changed)
    end
  end

  defp check_target_epoch(_target, _call_opts), do: :ok

  defp workspace_call_opts(
         %__MODULE__{client: client, scope: {client, {conn, epoch} = lease}},
         deadline
       )
       when is_pid(conn) and is_integer(epoch) and epoch > 0 do
    opts = [epoch: lease]
    {:ok, if(deadline, do: Keyword.put(opts, :deadline, deadline), else: opts)}
  end

  defp workspace_call_opts(%__MODULE__{scope: {_other, _lease}}, _deadline),
    do: Error.result(:foreign_target)

  defp workspace_call_opts(%__MODULE__{scope: nil}, deadline) do
    {:ok, if(deadline, do: [deadline: deadline], else: [])}
  end

  defp workspace_call_opts(_workspace, _deadline), do: Error.result(:invalid_target)

  defp parse_view(session_id, view, scope) when is_map(view) do
    rev = if is_integer(view["revision"]) and view["revision"] >= 0, do: view["revision"], else: 0
    raw_windows = if is_list(view["windows"]), do: view["windows"], else: []

    windows =
      Enum.flat_map(raw_windows, fn
        %{} = w ->
          wid = w["window_id"] || w["id"]

          if is_binary(wid) and byte_size(wid) > 0 do
            block_ids = extract_window_block_ids(w)

            targets =
              Enum.map(block_ids, &%Target{session_id: session_id, block_id: &1, scope: scope})

            [%Window{id: wid, revision: rev, blocks: targets, data: w}]
          else
            []
          end

        _other ->
          []
      end)

    active = find_active_target(session_id, view, windows, scope)
    {windows, active}
  end

  defp parse_view(_session_id, _view, _scope), do: {[], nil}

  defp extract_window_block_ids(window) do
    cond do
      is_list(window["block_ids"]) ->
        Enum.filter(window["block_ids"], &(is_binary(&1) and byte_size(&1) > 0))

      is_map(window["layout"]) ->
        extract_layout_blocks(window["layout"])

      is_map(window["root"]) ->
        extract_layout_blocks(window["root"])

      true ->
        []
    end
  end

  defp extract_layout_blocks(%{"block_id" => bid}) when is_binary(bid) and byte_size(bid) > 0,
    do: [bid]

  defp extract_layout_blocks(%{"block" => %{"block_id" => bid}})
       when is_binary(bid) and byte_size(bid) > 0,
       do: [bid]

  defp extract_layout_blocks(%{"split" => %{"before" => before, "after" => following}}),
    do: extract_layout_blocks(before) ++ extract_layout_blocks(following)

  defp extract_layout_blocks(%{"before" => before, "after" => following}),
    do: extract_layout_blocks(before) ++ extract_layout_blocks(following)

  defp extract_layout_blocks(%{"children" => children}) when is_list(children),
    do: Enum.flat_map(children, &extract_layout_blocks/1)

  defp extract_layout_blocks(_other), do: []

  defp find_active_target(session_id, view, windows, scope) do
    active_wid = view["active_window_id"]

    active_window =
      Enum.find(windows, fn %Window{id: id} -> id == active_wid end) || List.first(windows)

    focused_bid =
      view["focused_block_id"] ||
        (active_window &&
           (active_window.data["focused_block_id"] || active_window.data["active_block_id"]))

    cond do
      is_binary(focused_bid) and byte_size(focused_bid) > 0 ->
        %Target{session_id: session_id, block_id: focused_bid, scope: scope}

      active_window != nil ->
        List.first(active_window.blocks)

      true ->
        first_target(windows)
    end
  end

  defp resolve_anchor(workspace, nil), do: primary_target(workspace)

  defp resolve_anchor(%__MODULE__{session_id: sid}, %Target{session_id: sid} = anchor),
    do: {:ok, anchor}

  defp resolve_anchor(_workspace, _invalid), do: Error.result(:invalid_target)

  defp first_target(windows) do
    Enum.find_value(windows, fn
      %Window{blocks: [first | _]} -> first
      _empty -> nil
    end)
  end

  defp append_blocks(windows, %Target{block_id: bid}, new_blocks) do
    Enum.map(windows, fn %Window{blocks: blocks} = window ->
      if Enum.any?(blocks, &(&1.block_id == bid)) do
        %{window | blocks: blocks ++ new_blocks}
      else
        window
      end
    end)
  end
end
