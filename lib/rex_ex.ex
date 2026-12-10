defmodule RexEx do
  @moduledoc """
  Direct access to the Rex server API from Elixir.

  Start a supervised client with `start_link/1` and use the returned PID
  for operations. `server_version/2` also provides a one-shot transport probe.
  """

  alias RexEx.{Config, Control, Error, Request}

  @typedoc "The supervisor PID that owns a RexEx client."
  @opaque client :: pid()

  @doc """
  Starts a client with its own supervisor and connection process.

  Options include `:socket` (absolute Unix path), `:timeout` (RPC milliseconds,
  default 10,000), `:connect_timeout` (default 5,000), `:max_pending` (default
  128), `:max_queued` (default 128), and `:reconnect_min` and
  `:reconnect_max` (default 100 and 5,000 ms).
  `:api_revision` accepts 30, 31, or `:auto` (the default, offering both).
  `scope_targets` defaults to `true`, requiring block targets to be bound to
  this client and control epoch (`RexEx.Target.bind/3` binds raw IDs explicitly;
  set `scope_targets: false` or use `RexEx.call/4` for unscoped raw-ID access).
  Set `resume: true` to attempt the documented control and terminal-data
  handshakes after an interrupted socket. Control subscribers still get a gap.
  Set `telemetry: true` to enable asynchronous events when Telemetry is installed.
  `:endpoint` accepts a validated `RexEx.Endpoint` as an alternative to `:socket`.
  In the absence of an explicit endpoint, the client uses a local Unix
  `REX_SERVER` or the observed Linux personal-server path.
  """
  @spec start_link(keyword()) :: {:ok, client()} | {:error, term()}
  def start_link(opts) do
    with {:ok, config} <- Config.new(opts), do: RexEx.Supervisor.start_link(config)
  end

  @doc "Returns a child specification for hosting a client in an application supervisor."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  @doc "Waits for a successful handshake within `:timeout` milliseconds (default 5,000)."
  @spec await_ready(client(), keyword()) :: :ok | {:error, Error.t()}
  def await_ready(client, opts \\ []) do
    with {:ok, timeout} <- timeout_option(opts, 5_000) do
      deadline = Request.now() + timeout
      connection_call(client, {:await, deadline}, deadline)
    end
  end

  @doc """
  Calls a method under the negotiated revision with a JSON object or `nil` for no arguments.

  Pass `:timeout` to override the client's RPC deadline, including mailbox
  wait and transport send. Queue or pending capacity exhaustion returns
  `:busy` before sending. A timeout or disconnect after transport commit
  leaves the outcome unknown. RexEx never replays requests. Raw RPCs use
  the client's attachment state.
  """
  @spec call(client(), String.t(), map() | nil, keyword()) ::
          {:ok, term()} | {:error, Error.t()}
  def call(client, method, params \\ nil, opts \\ [])

  def call(client, method, params, opts)
      when is_binary(method) and byte_size(method) > 0 and (is_map(params) or is_nil(params)) do
    entered = Request.now()

    with {:ok, timeout} <- timeout_option(opts, nil),
         true <- is_nil(params) or not is_struct(params),
         {:ok, deadline} <- Request.deadline(client, timeout, entered) do
      connection_call(client, {:rpc, method, params, nil}, deadline)
    else
      false -> Error.result(:invalid_payload)
      {:error, _error} = error -> error
    end
  end

  def call(_client, _method, _params, _opts), do: Error.result(:invalid_request)

  @doc "Returns the current connection phase, epoch number and most recent connection failure."
  @spec connection_status(client()) :: map() | {:error, Error.t()}
  def connection_status(client), do: connection_call(client, :status)

  @doc "Returns bounded resource counts for the control mailbox, requests and subscriptions."
  @spec stats(client()) :: {:ok, map()} | {:error, Error.t()}
  def stats(client), do: connection_call(client, :stats)

  @doc "Stops the client supervisor and closes the socket."
  @spec stop(client()) :: :ok
  def stop(client), do: Supervisor.stop(client)

  @doc false
  def connection_call(client, message, deadline \\ nil, authorization \\ nil),
    do: Request.call(client, message, deadline, Request.now(), authorization)

  defp timeout_option([], default), do: {:ok, default}

  defp timeout_option([timeout: timeout], _default) do
    if Config.valid_timeout?(timeout), do: {:ok, timeout}, else: Error.result(:invalid_options)
  end

  defp timeout_option(_opts, _default), do: Error.result(:invalid_options)

  @typedoc "The required result fields and any optional metadata, with string keys."
  @type version :: %{required(String.t()) => term()}

  @typedoc "The stage that rejected or failed to complete the probe."
  @type stage :: :options | :connect | :upgrade | :handshake | :rpc

  @doc """
  Connects to an explicit absolute Unix socket path and calls `server.version`.

  The path is passed as-is, so it may contain spaces. The only option is
  `:timeout`, a positive millisecond budget for connecting and waiting for
  the upgrade, welcome and response. It defaults to 5,000.

  Returns the version map or `{:error, {stage, reason}}`. On success the probe
  sends a normal WebSocket close. It always releases the underlying socket
  and makes a single request.
  """
  @spec server_version(binary(), timeout: pos_integer()) ::
          {:ok, version()} | {:error, {stage(), term()}}
  def server_version(socket_path, opts \\ []) do
    with :ok <- validate_path(socket_path),
         {:ok, timeout} <- validate_options(opts) do
      Control.server_version(socket_path, timeout)
    end
  end

  defp validate_path(<<"/", rest::binary>>) when byte_size(rest) > 0 do
    case :binary.match(rest, <<0>>) do
      :nomatch -> :ok
      _match -> {:error, {:options, :invalid_socket_path}}
    end
  end

  defp validate_path(_path), do: {:error, {:options, :invalid_socket_path}}

  defp validate_options([]), do: {:ok, 5_000}

  defp validate_options(timeout: timeout) when is_integer(timeout) and timeout > 0,
    do: {:ok, timeout}

  defp validate_options(_opts), do: {:error, {:options, :invalid_options}}
end
