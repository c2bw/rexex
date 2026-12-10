defmodule RexEx.Fleet do
  @moduledoc """
  An optional owner for independent Rex clients identified by binary aliases.

  Each entry requires an explicit endpoint. A fleet neither reads nor
  modifies Rex's saved host list. Adding a client starts its supervisor;
  wait for readiness with `RexEx.await_ready/2`.
  """

  use Supervisor

  alias RexEx.{Config, Error, Server}
  alias RexEx.Fleet.Manager

  @opaque t :: pid()

  @doc "Starts a fleet. The `:max_clients` limit defaults to 16 and accepts 1 through 64."
  @spec start_link(keyword()) :: {:ok, t()} | {:error, term()}
  def start_link(opts \\ [])
  def start_link([]), do: start_link(max_clients: 16)

  def start_link(max_clients: count) when count in 1..64,
    do: Supervisor.start_link(__MODULE__, count)

  def start_link(_opts), do: Error.result(:invalid_options)

  @doc "Returns a child specification for hosting a fleet in an application supervisor."
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [opts]}, type: :supervisor}

  @doc "Adds an owned client under a unique binary alias."
  @spec add(t(), binary(), keyword()) :: {:ok, RexEx.client()} | {:error, Error.t()}
  def add(fleet, name, opts) when is_binary(name) and byte_size(name) in 1..128 do
    if Keyword.keyword?(opts) and
         (Keyword.has_key?(opts, :socket) or Keyword.has_key?(opts, :endpoint)),
       do: call(fleet, {:add, name, Keyword.put(opts, :scope_targets, true)}),
       else: Error.result(:endpoint_required)
  end

  def add(_fleet, _name, _opts), do: Error.result(:invalid_alias)

  @doc "Looks up the client currently owned at an alias."
  @spec lookup(t(), binary()) :: {:ok, RexEx.client()} | {:error, Error.t()}
  def lookup(fleet, name), do: call(fleet, {:lookup, name})

  @doc "Returns a map of current aliases to client supervisors."
  @spec list(t()) :: {:ok, map()} | {:error, Error.t()}
  def list(fleet), do: call(fleet, :list)

  @doc "Closes the client owned at an alias and removes the entry."
  @spec remove(t(), binary()) :: :ok | {:error, Error.t()}
  def remove(fleet, name), do: call(fleet, {:remove, name})

  @doc """
  Collects read-only status from all clients and returns a result per alias.
  `:timeout` is per host (default 2,000 ms); `:max_concurrency` defaults to 4.
  """
  @spec status(t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def status(fleet, opts \\ []) do
    validations = %{timeout: &Config.valid_timeout?/1, max_concurrency: &(&1 in 1..16)}

    with {:ok, params} <- RexEx.Domain.params(opts, validations),
         {:ok, clients} <- list(fleet) do
      entries = Enum.sort(clients)
      timeout = Map.get(params, "timeout", 2_000)
      workers = Map.get(params, "max_concurrency", 4)

      results =
        Task.async_stream(entries, fn {_name, client} -> Server.status(client) end,
          max_concurrency: workers,
          timeout: timeout,
          on_timeout: :kill_task
        )

      {:ok,
       Map.new(Enum.zip(entries, results), fn {{name, _client}, result} ->
         {name, status_result(result)}
       end)}
    end
  end

  @doc "Stops the fleet and its owned client supervisors."
  @spec stop(t()) :: :ok
  def stop(fleet), do: Supervisor.stop(fleet)

  @impl true
  def init(limit) do
    clients =
      Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one}, id: :fleet_clients)

    Supervisor.init([clients, {Manager, limit}], strategy: :one_for_all)
  end

  defp status_result({:ok, result}), do: result
  defp status_result({:exit, :timeout}), do: Error.result(:timeout)
  defp status_result({:exit, _reason}), do: Error.result(:client_stopped)

  defp call(fleet, request) when is_pid(fleet) do
    children = Supervisor.which_children(fleet)

    with {Manager, manager, :worker, _modules} when is_pid(manager) <-
           List.keyfind(children, Manager, 0),
         {:fleet_clients, clients, :supervisor, _modules} when is_pid(clients) <-
           List.keyfind(children, :fleet_clients, 0) do
      GenServer.call(manager, {request, clients}, :infinity)
    else
      _unavailable -> Error.result(:fleet_stopped)
    end
  catch
    :exit, _reason -> Error.result(:fleet_stopped)
  end

  defp call(_fleet, _request), do: Error.result(:invalid_fleet)
end

defmodule RexEx.Fleet.Manager do
  @moduledoc false

  use GenServer

  alias RexEx.Error

  def start_link(limit), do: GenServer.start_link(__MODULE__, limit)

  @impl true
  def init(limit), do: {:ok, %{limit: limit, entries: %{}}}

  @impl true
  def handle_call({{:add, name, opts}, supervisor}, _from, state) do
    cond do
      Map.has_key?(state.entries, name) ->
        {:reply, Error.result(:alias_in_use), state}

      map_size(state.entries) >= state.limit ->
        {:reply, Error.result(:client_limit), state}

      true ->
        start_client(state, supervisor, name, opts)
    end
  end

  def handle_call({{:lookup, name}, _supervisor}, _from, state) do
    case state.entries do
      %{^name => {pid, _ref}} -> {:reply, {:ok, pid}, state}
      _missing -> {:reply, Error.result(:unknown_alias), state}
    end
  end

  def handle_call({:list, _supervisor}, _from, state) do
    {:reply, {:ok, Map.new(state.entries, fn {name, {pid, _ref}} -> {name, pid} end)}, state}
  end

  def handle_call({{:remove, name}, supervisor}, _from, state) do
    case Map.pop(state.entries, name) do
      {nil, _entries} ->
        {:reply, Error.result(:unknown_alias), state}

      {{pid, ref}, entries} ->
        Process.demonitor(ref, [:flush])
        DynamicSupervisor.terminate_child(supervisor, pid)
        {:reply, :ok, %{state | entries: entries}}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply,
     %{
       state
       | entries: Map.reject(state.entries, fn {_name, {_pid, monitor}} -> monitor == ref end)
     }}
  end

  defp start_client(state, supervisor, name, opts) do
    child = Supervisor.child_spec({RexEx, opts}, restart: :temporary)

    case DynamicSupervisor.start_child(supervisor, child) do
      {:ok, client} ->
        entries = Map.put(state.entries, name, {client, Process.monitor(client)})
        {:reply, {:ok, client}, %{state | entries: entries}}

      {:error, %Error{} = error} ->
        {:reply, {:error, error}, state}

      {:error, reason} ->
        {:reply, Error.result(:client_start_failed, reason), state}
    end
  end
end
