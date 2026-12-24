defmodule RexEx.Exec do
  @moduledoc """
  Direct command execution inside an owned Rex terminal block.

  Runs `[program | args]` directly with `shell: "none"` and
  `exit_on_completion: false` rather than typing into an interactive shell.
  Exit status comes from Rex's terminal process lifecycle (`child_exited` /
  `com.superlogical.terminal.process`) and output is read through bounded
  snapshots.

  `run/3` enforces a single absolute monotonic `:timeout` across resource
  creation, attachment, exit wait, and output collection, and uses a separate
  bounded `:cleanup_timeout` budget when tearing down the owned session or
  window. Cleanup errors are explicitly reported rather than silently discarded.
  """

  alias RexEx.{
    Config,
    Domain,
    Error,
    Layout,
    ProgramStatus,
    Request,
    Sessions,
    Target,
    Terminals,
    TerminalWait,
    Windows
  }

  @start_keys [:cwd, :env, :path_prepend, :label, :session_id, :timeout, :cleanup_timeout]
  @await_keys [:timeout, :max_bytes, :format, :trim, :unwrap]
  @run_keys Enum.uniq(@start_keys ++ @await_keys)
  @default_timeout 10_000
  @default_cleanup_timeout 2_000
  @default_max_bytes 65_536
  @max_output_bytes 262_144

  defmodule Handle do
    @moduledoc """
    An active direct-execution handle created by `RexEx.Exec.start/3`.

    Carries the originating client and connection epoch in `:scope` so
    operations and cleanup cannot act through a stale handle after reconnect.
    """

    @enforce_keys [:client, :session_id, :target, :owned_session]
    defstruct [:client, :session_id, :window_id, :target, :owned_session, :scope]

    @type t :: %__MODULE__{
            client: RexEx.client(),
            session_id: String.t(),
            window_id: String.t() | nil,
            target: Target.t(),
            owned_session: boolean(),
            scope: Target.scope() | nil
          }
  end

  defmodule Result do
    @moduledoc """
    The bounded output, exit status, and cleanup status of a completed
    `RexEx.Exec` run.
    """

    @enforce_keys [:exit_code, :output, :truncated, :format, :session_id, :target]
    defstruct [
      :exit_code,
      :error,
      :output,
      :truncated,
      :format,
      :session_id,
      :target,
      cleanup: :not_run
    ]

    @type cleanup_status :: :ok | {:error, Error.t()} | :not_run

    @type t :: %__MODULE__{
            exit_code: integer(),
            error: String.t() | nil,
            output: String.t(),
            truncated: boolean(),
            format: String.t(),
            session_id: String.t(),
            target: Target.t(),
            cleanup: cleanup_status()
          }
  end

  @doc """
  Runs `command` (`[program | args]`) directly in a disposable Rex session (or
  a new window inside `:session_id`), waits for exit and reads bounded output
  within one monotonic `:timeout`, and attempts bounded cleanup using
  `:cleanup_timeout`.

  Options:
  - Start: `:cwd`, `:env`, `:path_prepend`, `:label`, `:session_id`
  - Execution: `:timeout` (default 10,000 ms), `:max_bytes` (1–262,144,
    default 65,536), `:format` (`"text"`, `"html"`, or `"vt"`, default `"text"`),
    `:trim` (default `true`), `:unwrap` (default `false`)
  - Cleanup: `:cleanup_timeout` (default 2,000 ms)

  When execution succeeds, `%RexEx.Exec.Result{cleanup: :ok | {:error, error}}`
  preserves both the result and the cleanup outcome. When execution fails and
  cleanup also fails, returns `%RexEx.Error{kind: :cleanup_failed, reason: %{operation_error: err, cleanup_error: cleanup_err}}`.
  """
  @spec run(RexEx.client(), [String.t(), ...], keyword()) ::
          {:ok, Result.t()} | {:error, Error.t()}
  def run(client, command, opts \\ []) do
    with :ok <- validate_command(command),
         true <- Keyword.keyword?(opts),
         [] <- Keyword.keys(opts) -- @run_keys,
         {:ok, start_params} <- validate_start_opts(Keyword.take(opts, @start_keys)),
         {:ok, await_params} <- validate_await_opts(Keyword.take(opts, @await_keys)) do
      timeout = Map.get(await_params, "timeout", @default_timeout)
      cleanup_timeout = Map.get(start_params, "cleanup_timeout", @default_cleanup_timeout)
      deadline = Request.now() + timeout

      with {:ok, handle} <- start_until(client, command, start_params, deadline, cleanup_timeout) do
        op_result = await_until(handle, await_params, deadline)
        cleanup_result = cancel(handle, timeout: cleanup_timeout)
        combine_run_result(op_result, cleanup_result)
      end
    else
      false -> Error.result(:invalid_options)
      [_unknown | _] -> Error.result(:invalid_options)
      {:error, _error} = error -> error
    end
  end

  @doc """
  Starts `command` (`[program | args]`) directly with `shell: "none"` and
  returns an `%RexEx.Exec.Handle{}` bound to the originating client and epoch.

  If Rex creates a session or window but returns a malformed or empty block
  list, `start/3` attempts bounded cleanup (`:cleanup_timeout`, default 2,000 ms)
  of that verified owned resource before returning the error.
  """
  @spec start(RexEx.client(), [String.t(), ...], keyword()) ::
          {:ok, Handle.t()} | {:error, Error.t()}
  def start(client, command, opts \\ []) do
    with :ok <- validate_command(command),
         {:ok, start_params} <- validate_start_opts(opts) do
      deadline =
        case Map.get(start_params, "timeout") do
          nil -> nil
          ms -> Request.now() + ms
        end

      cleanup_timeout = Map.get(start_params, "cleanup_timeout", @default_cleanup_timeout)
      start_until(client, command, start_params, deadline, cleanup_timeout)
    end
  end

  @doc """
  Waits for a started command handle to exit within `:timeout` and reads its
  bounded terminal output under the same monotonic deadline.

  A partial snapshot sets `truncated: true` on the returned `%RexEx.Exec.Result{}`.
  """
  @spec await(Handle.t(), keyword()) :: {:ok, Result.t()} | {:error, Error.t()}
  def await(handle, opts \\ [])

  def await(%Handle{} = handle, opts) do
    with {:ok, params} <- validate_await_opts(opts) do
      timeout = Map.get(params, "timeout", @default_timeout)
      await_until(handle, params, Request.now() + timeout)
    end
  end

  def await(_handle, _opts), do: Error.result(:invalid_options)

  @doc "Sends Ctrl+C (`<<3>>`) to the running command's terminal."
  @spec interrupt(Handle.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def interrupt(%Handle{client: client, target: target}), do: Terminals.interrupt(client, target)
  def interrupt(_handle), do: Error.result(:invalid_options)

  @doc "Writes raw terminal input bytes to the running command's terminal."
  @spec write(Handle.t(), String.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def write(%Handle{client: client, target: target}, data),
    do: Terminals.write(client, target, data)

  def write(_handle, _data), do: Error.result(:invalid_options)

  @doc "Sends a literal paste event to the running command's terminal."
  @spec paste(Handle.t(), String.t()) :: :ok | {:error, Error.t()}
  def paste(%Handle{client: client, target: target}, text),
    do: Terminals.paste(client, target, text)

  def paste(_handle, _text), do: Error.result(:invalid_options)

  @doc "Reads a bounded terminal snapshot from the running or completed command."
  @spec read(Handle.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def read(handle, opts \\ [])

  def read(%Handle{client: client, target: target}, opts),
    do: Terminals.read(client, target, opts)

  def read(_handle, _opts), do: Error.result(:invalid_options)

  @doc "Reads process metadata and last exit status for the execution handle."
  @spec process_info(Handle.t()) :: {:ok, map()} | {:error, Error.t()}
  def process_info(%Handle{client: client, target: target}),
    do: Terminals.process_info(client, target)

  def process_info(_handle), do: Error.result(:invalid_options)

  @doc "Reads current OSC 7501 Program Status records for the execution handle."
  @spec program_status(Handle.t()) :: {:ok, [ProgramStatus.t()]} | {:error, Error.t()}
  def program_status(%Handle{client: client, target: target}),
    do: ProgramStatus.list(client, target)

  def program_status(_handle), do: Error.result(:invalid_options)

  @doc """
  Experimentally streams raw terminal bytes from the execution handle.
  Delegates to `RexEx.Terminals.stream/3`.
  """
  @spec stream(Handle.t(), keyword()) :: Enumerable.t()
  def stream(handle, opts \\ [])

  def stream(%Handle{client: client, target: target}, opts),
    do: Terminals.stream(client, target, opts)

  def stream(_handle, _opts),
    do:
      Stream.resource(
        fn -> :once end,
        fn
          :once -> {[Error.result(:invalid_options)], :done}
          :done -> {:halt, :done}
        end,
        fn _ -> :ok end
      )

  @doc """
  Terminates and cleans up the owned session (or owned window/block when started
  in an existing `:session_id`), bound to the handle's originating client and
  connection epoch.

  Accepts `:timeout` (default 2,000 ms) for the cleanup deadline.
  """
  @spec cancel(Handle.t(), keyword()) :: :ok | {:error, Error.t()}
  def cancel(handle, opts \\ [])

  def cancel(%Handle{} = handle, opts) do
    with {:ok, params} <- Domain.params(opts, %{timeout: &Config.valid_timeout?/1}),
         timeout = Map.get(params, "timeout", @default_cleanup_timeout),
         deadline = Request.now() + timeout,
         {:ok, call_opts} <- handle_call_opts(handle, deadline) do
      do_cancel(handle, call_opts)
    end
  end

  def cancel(_handle, _opts), do: Error.result(:invalid_options)

  defp do_cancel(%Handle{client: client, session_id: sid, owned_session: true}, call_opts),
    do: Sessions.destroy_scoped(client, sid, call_opts)

  defp do_cancel(
         %Handle{client: client, session_id: sid, window_id: wid, owned_session: false},
         call_opts
       )
       when is_binary(wid) and byte_size(wid) > 0 do
    case Windows.close_scoped(client, sid, wid, call_opts) do
      {:ok, _rev} -> :ok
      {:error, _error} = error -> error
    end
  end

  defp do_cancel(%Handle{client: client, target: target, owned_session: false}, call_opts) do
    case Domain.attached(
           client,
           target.session_id,
           "block.close",
           %{"block_id" => target.block_id},
           call_opts
         )
         |> Domain.revision() do
      {:ok, _rev} -> :ok
      {:error, _error} = error -> error
    end
  end

  defp start_until(client, command, start_params, deadline, cleanup_timeout) do
    with {:ok, layout} <- build_layout(command, start_params) do
      case Map.get(start_params, "session_id") do
        nil ->
          label = Map.get(start_params, "label") || unique_label()

          case Sessions.create_scoped(client, [label: label, layout: layout], deadline) do
            {:ok, session, scope} ->
              case extract_single_target(session.initial_windows) do
                {:ok, window_id, target} ->
                  {:ok,
                   %Handle{
                     client: client,
                     session_id: session.id,
                     window_id: window_id,
                     target: target,
                     owned_session: true,
                     scope: scope
                   }}

                {:error, err} ->
                  reconcile_partial_session(client, session.id, scope, err, cleanup_timeout)
              end

            {:error, err, {:created_session, sid, scope}} ->
              reconcile_partial_session(client, sid, scope, err, cleanup_timeout)

            {:error, _error} = error ->
              error
          end

        session_id ->
          window_opts =
            case Map.get(start_params, "label") do
              nil -> [focus: false]
              label -> [window_label: label, focus: false]
            end

          call_opts = if deadline, do: [deadline: deadline], else: []

          case Windows.create_scoped(client, session_id, layout, window_opts, call_opts) do
            {:ok, window, scope} ->
              case extract_single_target([window]) do
                {:ok, window_id, target} ->
                  {:ok,
                   %Handle{
                     client: client,
                     session_id: session_id,
                     window_id: window_id,
                     target: target,
                     owned_session: false,
                     scope: scope
                   }}

                {:error, err} ->
                  reconcile_partial_window(
                    client,
                    session_id,
                    window.id,
                    scope,
                    err,
                    cleanup_timeout
                  )
              end

            {:error, err, {:created_window, wid, scope}} ->
              reconcile_partial_window(client, session_id, wid, scope, err, cleanup_timeout)

            {:error, _error} = error ->
              error
          end
      end
    end
  end

  defp reconcile_partial_session(client, sid, scope, original_err, cleanup_timeout) do
    deadline = Request.now() + cleanup_timeout
    call_opts = scope_to_call_opts(client, scope, deadline)

    case call_opts do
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

  defp reconcile_partial_window(client, sid, wid, scope, original_err, cleanup_timeout) do
    deadline = Request.now() + cleanup_timeout

    case scope_to_call_opts(client, scope, deadline) do
      {:ok, opts} ->
        case Windows.close_scoped(client, sid, wid, opts) do
          {:ok, _rev} ->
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

  defp await_until(%Handle{client: client, target: target} = handle, params, deadline) do
    max_bytes = Map.get(params, "max_bytes", @default_max_bytes)
    format = Map.get(params, "format", "text")
    trim = Map.get(params, "trim", true)
    unwrap = Map.get(params, "unwrap", false)

    with {:ok, %{"exit_code" => code} = exit_info} <-
           TerminalWait.exit_until(client, target, [], deadline),
         :ok <- check_deadline(deadline),
         {:ok, %{"content" => content} = snapshot} <-
           Terminals.read_until(
             client,
             target,
             [format: format, trim: trim, unwrap: unwrap, max_bytes: max_bytes],
             deadline
           ) do
      truncated = not is_nil(snapshot["id"]) or snapshot["eof"] == false

      {:ok,
       %Result{
         exit_code: code,
         error: exit_info["error"],
         output: content,
         truncated: truncated,
         format: format,
         session_id: handle.session_id,
         target: target,
         cleanup: :not_run
       }}
    end
  end

  defp combine_run_result({:ok, %Result{} = result}, cleanup_result) do
    {:ok, %{result | cleanup: cleanup_result}}
  end

  defp combine_run_result({:error, op_err}, :ok), do: {:error, op_err}

  defp combine_run_result({:error, op_err}, {:error, cleanup_err}) do
    Error.result(
      :cleanup_failed,
      %{operation_error: op_err, cleanup_error: cleanup_err},
      op_err.outcome
    )
  end

  defp handle_call_opts(%Handle{client: client, scope: scope, target: target}, deadline) do
    case scope do
      nil -> Target.options(client, target, deadline)
      _present -> scope_to_call_opts(client, scope, deadline)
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

  defp validate_command([program | _args] = command)
       when is_binary(program) and byte_size(program) > 0 do
    if Domain.strings(command), do: :ok, else: Error.result(:invalid_input)
  end

  defp validate_command(_invalid), do: Error.result(:invalid_input)

  defp validate_start_opts(opts) do
    fields = %{
      cwd: &Domain.string/1,
      env: &Domain.object/1,
      path_prepend: &Domain.strings/1,
      label: &Domain.string/1,
      session_id: &(is_binary(&1) and byte_size(&1) > 0),
      timeout: &Config.valid_timeout?/1,
      cleanup_timeout: &Config.valid_timeout?/1
    }

    Domain.params(opts, fields)
  end

  defp validate_await_opts(opts) do
    fields = %{
      timeout: &Config.valid_timeout?/1,
      max_bytes: &(is_integer(&1) and &1 in 1..@max_output_bytes),
      format: &(&1 in ["text", "html", "vt"]),
      trim: &is_boolean/1,
      unwrap: &is_boolean/1
    }

    Domain.params(opts, fields)
  end

  defp build_layout(command, params) do
    layout_opts =
      [shell: "none", command: command, exit_on_completion: false]
      |> maybe_put(:cwd, Map.get(params, "cwd"))
      |> maybe_put(:env, Map.get(params, "env"))
      |> maybe_put(:path_prepend, Map.get(params, "path_prepend"))

    {:ok, Layout.terminal(layout_opts)}
  rescue
    ArgumentError -> Error.result(:invalid_options)
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  defp extract_single_target([%{id: wid, blocks: [%Target{} = target | _]} | _]),
    do: {:ok, wid, target}

  defp extract_single_target(_other), do: Domain.invalid_response()

  defp check_deadline(deadline) do
    if Request.remaining(deadline) > 0, do: :ok, else: Error.result(:timeout)
  end

  defp unique_label do
    "rexex-exec-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
  end
end
