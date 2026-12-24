defmodule RexEx.ForwardOwner do
  @moduledoc false

  use GenServer, restart: :temporary

  alias RexEx.{Domain, Error, Events, ForwardRelay, Forwards, Request, Target}

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  def call(pid, request, timeout) do
    GenServer.call(pid, request, timeout)
  catch
    :exit, _reason -> Error.result(:cleanup_unknown, nil, :outcome_unknown)
  end

  def ready(pid, setup) do
    case GenServer.call(pid, :ready, Request.remaining(setup.deadline)) do
      {:ok, _forward} = result ->
        if Process.alive?(pid) and Request.remaining(setup.deadline) > 0 and
             :atomics.compare_exchange(setup.gate, 1, 0, 1) == :ok do
          GenServer.cast(pid, :activate)
          result
        else
          cancel(pid, setup)
        end

      {:error, _error} = error ->
        error
    end
  catch
    :exit, _reason -> cancel(pid, setup)
  end

  defp cancel(pid, setup) do
    outcome = cancel_setup_request(setup)
    GenServer.cast(pid, :cancel_setup)
    reason = if outcome == :outcome_unknown, do: locator(setup)
    Error.result(:timeout, reason, outcome)
  end

  def cancel_setup_request(setup) do
    :atomics.compare_exchange(setup.gate, 1, 0, 2)
    Request.abandon(setup.authorization)
  end

  @impl true
  def init({client, owner, options, epoch, socket_path}) do
    Process.flag(:trap_exit, true)

    {:ok,
     %{
       client: client,
       owner: owner,
       options: options,
       epoch: epoch,
       socket_path: socket_path,
       monitor: Process.monitor(owner),
       listener: nil,
       acceptor: nil,
       accepting: false,
       target: nil,
       ref: nil,
       address: nil,
       error: nil,
       reconcile: false,
       timer: Process.send_after(self(), :setup_expired, Request.remaining(options.deadline)),
       relays: %{}
     }, {:continue, :open}}
  end

  @impl true
  def handle_continue(:open, state) do
    if setup_active?(state), do: bind(state), else: cancel_setup(state)
  end

  defp bind(state) do
    case :gen_tcp.listen(state.options.listen, [
           :binary,
           active: false,
           ip: {127, 0, 0, 1},
           reuseaddr: true,
           backlog: 16,
           exit_on_close: false,
           send_timeout: state.options.idle_timeout,
           buffer: 65_536
         ]) do
      {:ok, listener} ->
        {:ok, port} = :inet.port(listener)
        configure(%{state | listener: listener, address: {"127.0.0.1", port}})

      {:error, reason} ->
        failed(state, Error.result(:listen_failed, reason))
    end
  end

  defp configure(state) do
    case Events.closures(state.client, state.options.sid, state.options.deadline) do
      {:ok, ref, epoch} when epoch == state.epoch ->
        state = %{state | ref: ref}

        if setup_active?(state) do
          case open_block(state) do
            {:ok, target} ->
              {:noreply, %{state | target: target}}

            {:error, %Error{outcome: :not_sent}} = error ->
              failed(state, error)

            {:error, %Error{kind: kind, outcome: outcome}} = error ->
              reconcile = outcome == :outcome_unknown or kind == :invalid_response
              failed(%{state | reconcile: reconcile}, error)
          end
        else
          cancel_setup(state)
        end

      {:ok, _ref, _epoch} ->
        failed(state, Error.result(:connection_changed))

      {:error, _error} = error ->
        failed(state, error)
    end
  end

  defp setup_active?(state) do
    Process.alive?(state.owner) and Request.remaining(state.options.deadline) > 0 and
      :atomics.get(state.options.gate, 1) == 0
  end

  defp failed(state, error) do
    state = close_local(state)
    {:noreply, %{state | error: error}}
  end

  @impl true
  def handle_call(:ready, {owner, _}, %{error: nil, owner: owner} = state) do
    {:reply, {:ok, %Forwards{pid: self(), address: state.address, target: state.target}}, state}
  end

  def handle_call(:ready, {owner, _}, %{owner: owner, error: error} = state) do
    state = reconcile_setup(state)
    {:stop, :normal, error, state}
  end

  def handle_call(:ready, _from, state), do: {:reply, Error.result(:foreign_forward), state}

  def handle_call({:close, client}, {owner, _tag}, %{client: client, owner: owner} = state) do
    state = close_local(state)
    result = cleanup(state)
    {:stop, :normal, result, state}
  end

  def handle_call({:close, _client}, _from, state),
    do: {:reply, Error.result(:foreign_forward), state}

  @impl true
  def handle_cast(:activate, state) do
    if :atomics.get(state.options.gate, 1) == 1 and is_nil(state.acceptor) do
      Process.cancel_timer(state.timer)
      owner = self()
      listener = state.listener
      acceptor = spawn_link(fn -> accept_loop(listener, owner) end)
      {:noreply, permit(%{state | acceptor: acceptor})}
    else
      {:noreply, state}
    end
  end

  def handle_cast(:cancel_setup, state), do: cancel_setup(state)

  @impl true
  def handle_info(:setup_expired, state), do: cancel_setup(state)

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{monitor: ref} = state),
    do:
      if(:atomics.get(state.options.gate, 1) == 1,
        do: stop(state, :owner_down),
        else: cancel_setup(state)
      )

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state),
    do: {:noreply, permit(%{state | relays: Map.delete(state.relays, ref)})}

  def handle_info({:accepted, socket}, state) do
    owner = self()

    # Linked as well as monitored, since a relay blocked in a send cannot see its
    # owner's :DOWN message.
    {pid, ref} =
      :erlang.spawn_opt(
        fn ->
          ForwardRelay.start(
            owner,
            state.client,
            state.target,
            state.epoch,
            state.socket_path,
            state.options
          )
        end,
        [:link, :monitor]
      )

    case :gen_tcp.controlling_process(socket, pid) do
      :ok ->
        send(pid, {:socket, socket})
        {:noreply, permit(%{state | relays: Map.put(state.relays, ref, pid), accepting: false})}

      {:error, _reason} ->
        :gen_tcp.close(socket)
        Process.exit(pid, :shutdown)
        Process.demonitor(ref, [:flush])
        {:noreply, permit(%{state | accepting: false})}
    end
  end

  def handle_info({:rex_ex, ref, {:event, envelope}}, %{ref: ref} = state) do
    Request.cast_ack(state.client, ref)

    if closed?(envelope, state.target),
      do: stop(%{state | target: nil}, :block_closed),
      else: {:noreply, state}
  end

  def handle_info({:rex_ex, ref, {:error, _error}}, %{ref: ref} = state),
    do: stop(state, :event_loss)

  def handle_info({:EXIT, pid, _reason}, %{acceptor: pid} = state),
    do: stop(state, :listener_closed)

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(reason, state) do
    close_local(state)

    if reason == :shutdown and state.target do
      send(
        state.owner,
        {:rex_ex_forward, self(),
         {:closed, :client_stopped, Error.result(:cleanup_unknown, state.target)}}
      )
    end

    :ok
  end

  @impl true
  def format_status(status) do
    status
    |> Map.update!(:state, fn state ->
      %{listening: not is_nil(state.listener), relays: map_size(state.relays)}
    end)
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
  end

  defp open_block(state) do
    {_host, port} = state.address

    args = %{
      "flavor" => "com.superlogical.tunnel.dial",
      "label" => state.options.label,
      "idempotency_key" => state.options.label,
      "options" => %{
        "host" => "127.0.0.1",
        "port" => state.options.destination,
        "client_address" => "127.0.0.1:#{port}"
      }
    }

    case Domain.attached(state.client, state.options.sid, "session.new_block", args,
           epoch: state.epoch,
           deadline: state.options.deadline,
           authorization: state.options.authorization,
           mode: :meta
         ) do
      {:ok, %{payload: %{"block_id" => bid}} = meta} when is_binary(bid) and bid != "" ->
        {:ok,
         %Target{
           session_id: state.options.sid,
           block_id: bid,
           scope: Target.scope(state.client, meta)
         }}

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  defp cancel_setup(state) do
    case :atomics.compare_exchange(state.options.gate, 1, 0, 2) do
      1 ->
        {:noreply, state}

      _cancelled ->
        cancel_setup_request(state.options)
        {:stop, :normal, state |> close_local() |> reconcile_setup()}
    end
  end

  defp reconcile_setup(%{target: nil, reconcile: false} = state), do: state

  defp reconcile_setup(state) do
    result = if state.target, do: cleanup(state), else: find_and_cleanup(state)

    send(state.owner, {:rex_ex_forward_setup, state.options.label, result})
    %{state | target: nil, reconcile: false}
  end

  defp find_and_cleanup(state) do
    %{sid: sid, label: label} = state.options
    deadline = Request.now() + 1_000

    with {:ok, blocks} <- list_blocks(state, deadline),
         [bid] <-
           for(
             %{"label" => ^label, "creator_name" => "com.superlogical.tunnel", "block_id" => bid} <-
               blocks,
             is_binary(bid) and bid != "",
             do: bid
           ) do
      cleanup(%{state | target: %Target{session_id: sid, block_id: bid}}, deadline)
    else
      _unresolved -> Error.result(:cleanup_unknown, locator(state.options), :outcome_unknown)
    end
  end

  defp list_blocks(state, deadline) do
    case Domain.attached(state.client, state.options.sid, "session.list_blocks", %{},
           epoch: state.epoch,
           deadline: deadline
         ) do
      {:ok, %{"blocks" => blocks}} when is_list(blocks) -> {:ok, blocks}
      {:ok, %{"blocks" => nil}} -> {:ok, []}
      result -> result
    end
  end

  defp locator(setup), do: %{session_id: setup.sid, label: setup.label}

  defp stop(state, reason) do
    case cancel_setup(state) do
      {:noreply, state} ->
        state = close_local(state)
        cleanup = cleanup(state)
        send(state.owner, {:rex_ex_forward, self(), {:closed, reason, cleanup}})
        {:stop, :normal, state}

      stopped ->
        stopped
    end
  end

  defp close_local(state) do
    if state.listener, do: :gen_tcp.close(state.listener)
    if state.acceptor, do: Process.exit(state.acceptor, :shutdown)
    Enum.each(state.relays, fn {_ref, pid} -> Process.exit(pid, :shutdown) end)
    %{state | listener: nil, acceptor: nil, relays: %{}}
  end

  defp cleanup(state, deadline \\ Request.now() + 1_000)

  defp cleanup(%{target: nil}, _deadline), do: :ok

  defp cleanup(%{target: target} = state, deadline) do
    case Domain.attached(
           state.client,
           target.session_id,
           "block.close",
           %{"block_id" => target.block_id},
           epoch: state.epoch,
           deadline: min(deadline, Request.now() + 500)
         ) do
      {:ok, _result} ->
        :ok

      {:error, %Error{reason: %{"code" => code}}}
      when code in ["not_found", "session_not_found"] ->
        :ok

      {:error, %Error{outcome: :outcome_unknown}} ->
        verify_closed(state, target, deadline)

      {:error, %Error{outcome: outcome}} ->
        Error.result(:cleanup_unknown, target, outcome)
    end
  end

  defp verify_closed(state, target, deadline) do
    with {:ok, blocks} <- list_blocks(state, deadline),
         true <- Enum.all?(blocks, &match?(%{"block_id" => id} when is_binary(id), &1)),
         false <- Enum.any?(blocks, &(&1["block_id"] == target.block_id)) do
      :ok
    else
      _unresolved -> Error.result(:cleanup_unknown, target, :outcome_unknown)
    end
  end

  defp permit(%{accepting: false} = state) do
    if is_pid(state.acceptor) and map_size(state.relays) < state.options.max_connections do
      send(state.acceptor, :accept)
      %{state | accepting: true}
    else
      state
    end
  end

  defp permit(state), do: state

  defp accept_loop(listener, owner) do
    receive do
      :accept -> :ok
    end

    with {:ok, socket} <- :gen_tcp.accept(listener),
         :ok <- :gen_tcp.controlling_process(socket, owner) do
      send(owner, {:accepted, socket})
      accept_loop(listener, owner)
    end
  end

  defp closed?(
         %{
           "payload" => %{
             "type" => "session_event",
             "payload" => %{
               "session_id" => sid,
               "event" => %{"type" => "block_closed", "payload" => %{"block_id" => bid}}
             }
           }
         },
         %Target{session_id: sid, block_id: bid}
       ),
       do: true

  defp closed?(
         %{"payload" => %{"type" => "session_destroyed", "payload" => %{"session_id" => sid}}},
         %Target{session_id: sid}
       ),
       do: true

  defp closed?(_event, _target), do: false
end
