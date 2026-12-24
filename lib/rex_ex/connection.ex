defmodule RexEx.Connection do
  @moduledoc false

  use GenServer

  alias RexEx.{Error, Instrumentation, Protocol, Request, Subscriptions, TerminalStream}

  def start_link(config), do: GenServer.start_link(__MODULE__, config)

  @impl true
  def init(config) do
    Process.flag(:trap_exit, true)
    admission = :ets.new(:rex_ex_admission, [:set, :public, write_concurrency: true])

    {:ok, _} =
      Registry.register(
        RexEx.ConnectionRegistry,
        config.client,
        {config.timeout, config.max_queued, admission}
      )

    Process.send_after(self(), :reclaim_admission, 1_000)

    {:ok,
     %{
       config: config,
       admission: admission,
       telemetry: Instrumentation.start(config.telemetry),
       dial_started: nil,
       transport: config.transport,
       socket: nil,
       contract: nil,
       continuation: nil,
       resume_candidate: nil,
       resume_outcome: :fresh,
       dial: nil,
       phase: :connecting,
       failure: nil,
       backoff: config.reconnect_min,
       next_id: 1,
       epoch: 0,
       pending: %{},
       attached: MapSet.new(),
       attaching: %{},
       waiters: %{},
       subscriptions: %{},
       event_seq: 0,
       streams: %{},
       forwards: %{},
       downloads: %{}
     }, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: connect(state)

  @impl true
  def handle_call(
        {:admitted, message, deadline, ticket, reservation},
        {caller, _tag} = from,
        state
      ) do
    Request.release(state.admission, reservation)

    case Request.valid(ticket, caller, deadline) do
      :ok -> handle_admitted(message, from, state, deadline, ticket)
      {:error, :expired} -> {:reply, Error.result(:timeout), state}
    end
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       phase: state.phase,
       epoch: state.epoch,
       failure: state.failure,
       revision: state.contract && state.contract.revision,
       resume: state.resume_outcome
     }, state}
  end

  def handle_call(:stats, _from, state) do
    {:message_queue_len, queue} = Process.info(self(), :message_queue_len)

    {:reply,
     {:ok,
      %{
        phase: state.phase,
        epoch: state.epoch,
        revision: state.contract && state.contract.revision,
        pending: map_size(state.pending),
        readiness_waiters: map_size(state.waiters),
        subscriptions: map_size(state.subscriptions),
        streams: map_size(state.streams),
        forwards: map_size(state.forwards),
        downloads: map_size(state.downloads),
        queued_calls: :ets.info(state.admission, :size),
        mailbox_depth: queue
      }}, state}
  end

  def handle_call(:target_scope, _from, %{phase: :ready} = state),
    do: {:reply, {:ok, state.config.scope_targets, lease(state)}, state}

  def handle_call(:target_scope, _from, state),
    do: {:reply, Error.result(:not_ready, state.failure), state}

  def handle_call(:contract, _from, %{phase: :ready} = state),
    do: {:reply, {:ok, state.contract, lease(state)}, state}

  def handle_call(:contract, _from, state),
    do: {:reply, Error.result(:not_ready, state.failure), state}

  def handle_call({:await, deadline}, from, state) do
    cond do
      permanently_incompatible?(state.failure) ->
        {:reply, handshake_error(state.failure), state}

      remaining(deadline) == 0 ->
        {:reply, Error.result(:timeout, state.failure), state}

      state.phase == :ready ->
        {:reply, :ok, state}

      map_size(state.waiters) >= state.config.max_pending ->
        {:reply, Error.result(:busy), state}

      true ->
        key = make_ref()

        waiters =
          Map.put(
            state.waiters,
            key,
            {monitor_call(from, {:ready_timeout, key}, remaining(deadline)), deadline}
          )

        {:noreply, %{state | waiters: waiters}}
    end
  end

  def handle_call({:rpc, method, params, timeout}, from, state),
    do: handle_call({:rpc, method, params, timeout, :raw, nil}, from, state)

  def handle_call({:rpc, method, params, timeout, mode, guard}, from, state),
    do:
      rpc(
        state,
        from,
        method,
        params,
        mode,
        guard,
        Request.now() + (timeout || state.config.timeout),
        nil
      )

  def handle_call({:attach, session_id, mode, guard}, from, state),
    do: handle_call({:attach, session_id, mode, guard, nil}, from, state)

  def handle_call({:attach, session_id, mode, guard, timeout}, from, state),
    do:
      attach(
        state,
        from,
        session_id,
        mode,
        guard,
        Request.now() + (timeout || state.config.timeout),
        nil
      )

  def handle_call(
        {:subscribe, scope, credit, buffer, priming, ticket},
        {pid, _},
        %{phase: :ready} = state
      ) do
    case Subscriptions.subscribe(
           Subscriptions.reap(state.subscriptions),
           pid,
           scope,
           credit,
           buffer,
           priming,
           ticket
         ) do
      {:ok, ref, subscriptions} ->
        {:reply, {:ok, ref, lease(state)}, %{state | subscriptions: subscriptions}}

      {:error, _error} = error ->
        {:reply, error, state}
    end
  end

  def handle_call({:subscribe, _, _, _, _, _}, _from, state),
    do: {:reply, Error.result(:not_ready, state.failure), state}

  def handle_call({:activate_subscription, ref, seq}, {pid, _}, state) do
    update_subscriptions(state, Subscriptions.activate(state.subscriptions, pid, ref, seq))
  end

  def handle_call({:ack_subscription, ref, count}, {pid, _}, state) do
    update_subscriptions(state, Subscriptions.ack(state.subscriptions, pid, ref, count))
  end

  def handle_call({:unsubscribe, ref}, {pid, _}, state) do
    {:reply, :ok,
     %{state | subscriptions: Subscriptions.unsubscribe(state.subscriptions, pid, ref)}}
  end

  def handle_call(
        {:stream_owner, _, _},
        _from,
        %{config: %{endpoint: %{kind: :bridge, allow_data?: false}}} = state
      ),
      do: {:reply, Error.result(:unsupported_capability, :bridge_data), state}

  def handle_call(
        {:stream_owner, target, epoch},
        _from,
        %{phase: :ready} = state
      ) do
    if lease(state) == epoch,
      do: handle_stream_owner(state, target),
      else: {:reply, Error.result(:connection_changed), state}
  end

  def handle_call({:stream_owner, _, _}, _from, state),
    do: {:reply, Error.result(:not_ready, state.failure), state}

  def handle_call(
        {:forward_owner, _, _},
        _from,
        %{config: %{endpoint: %{kind: :bridge, allow_data?: false}}} = state
      ),
      do: {:reply, Error.result(:unsupported_capability, :bridge_data), state}

  def handle_call(
        {:forward_owner, owner, options},
        _from,
        %{phase: :ready} = state
      )
      when map_size(state.forwards) < 16 do
    args = {state.config.client, owner, options, lease(state), state.config.socket}

    case DynamicSupervisor.start_child(
           RexEx.Supervisor.streams(state.config.client),
           {RexEx.ForwardOwner, args}
         ) do
      {:ok, pid} ->
        {:reply, {:ok, pid}, put_in(state.forwards[pid], Process.monitor(pid))}

      {:error, reason} ->
        {:reply, Error.result(:forward_start_failed, reason), state}
    end
  end

  def handle_call({:forward_owner, _, _}, _from, %{phase: :ready} = state),
    do: {:reply, Error.result(:forward_limit), state}

  def handle_call({:forward_owner, _, _}, _from, state),
    do: {:reply, Error.result(:not_ready, state.failure), state}

  def handle_call(
        {:reserve_download, _epoch},
        _from,
        %{config: %{endpoint: %{kind: :bridge, allow_data?: false}}} = state
      ),
      do: {:reply, Error.result(:unsupported_capability, :bridge_data), state}

  def handle_call({:reserve_download, epoch}, {pid, _tag}, %{phase: :ready} = state) do
    cond do
      lease(state) != epoch ->
        {:reply, Error.result(:connection_changed), state}

      map_size(state.downloads) >= 4 ->
        {:reply, Error.result(:transfer_limit), state}

      true ->
        monitor = Process.monitor(pid)
        {:reply, {:ok, state.config.socket}, put_in(state.downloads[monitor], pid)}
    end
  end

  def handle_call({:reserve_download, _epoch}, _from, state),
    do: {:reply, Error.result(:not_ready, state.failure), state}

  defp handle_admitted({:rpc, method, params, _timeout}, from, state, deadline, ticket),
    do: rpc(state, from, method, params, :raw, nil, deadline, ticket)

  defp handle_admitted(
         {:rpc, method, params, _timeout, mode, guard},
         from,
         state,
         deadline,
         ticket
       ),
       do: rpc(state, from, method, params, mode, guard, deadline, ticket)

  defp handle_admitted({:attach, sid, mode, guard}, from, state, deadline, ticket),
    do: attach(state, from, sid, mode, guard, deadline, ticket)

  defp handle_admitted({:attach, sid, mode, guard, _timeout}, from, state, deadline, ticket),
    do: attach(state, from, sid, mode, guard, deadline, ticket)

  defp handle_admitted(message, from, state, _deadline, _ticket),
    do: handle_call(message, from, state)

  defp rpc(%{phase: :ready} = state, from, method, params, mode, guard, deadline, ticket) do
    cond do
      not valid_guard?(state, guard) ->
        {:reply, Error.result(:connection_changed), state}

      busy?(state) ->
        {:reply, Error.result(:busy), state}

      true ->
        request(state, {from, mode}, method, params, deadline, :rpc, ticket)
    end
  end

  defp rpc(state, _, _, _, _, _, _, _),
    do: {:reply, Error.result(:not_ready, state.failure), state}

  defp attach(%{phase: :ready} = state, from, session_id, mode, guard, deadline, ticket) do
    cond do
      not valid_guard?(state, guard) ->
        {:reply, Error.result(:connection_changed), state}

      mode == :ensure and MapSet.member?(state.attached, session_id) ->
        {:reply, {:ok, lease(state)}, state}

      busy?(state) ->
        {:reply, Error.result(:busy), state}

      id = state.attaching[session_id] ->
        case Request.authorize(ticket, elem(from, 0), deadline) do
          {:ok, _remaining} ->
            entry = state.pending[id]
            entry = extend_attachment(entry, id, deadline)
            callers = add_caller(entry.callers, from, mode, {id, remaining(deadline)})
            {:noreply, put_in(state.pending[id], %{entry | callers: callers})}

          {:error, :expired} ->
            {:reply, Error.result(:timeout), state}
        end

      true ->
        request(
          state,
          {from, mode},
          "session.attach",
          %{"session_id" => session_id},
          deadline,
          {:attach, session_id},
          ticket
        )
    end
  end

  defp attach(state, _, _, _, _, _, _),
    do: {:reply, Error.result(:not_ready, state.failure), state}

  defp extend_attachment(entry, id, deadline) when deadline > entry.deadline do
    Process.cancel_timer(entry.timer)
    %{entry | deadline: deadline, timer: request_timer(id, deadline)}
  end

  defp extend_attachment(entry, _id, _deadline), do: entry

  defp handle_stream_owner(state, target) do
    sid = target.session_id
    bid = target.block_id
    key = {lease(state), sid, bid}

    case state.streams do
      %{^key => {pid, ref}} ->
        if Process.alive?(pid) do
          {:reply, {:ok, pid}, state}
        else
          Process.demonitor(ref, [:flush])
          state = %{state | streams: Map.delete(state.streams, key)}
          open_stream(state, target, key)
        end

      _missing ->
        open_stream(state, target, key)
    end
  end

  defp open_stream(state, target, {_epoch, sid, bid} = key) do
    if Enum.any?(state.streams, fn {{_epoch, old_sid, old_bid}, {pid, _ref}} ->
         old_sid == sid and old_bid == bid and Process.alive?(pid)
       end) do
      {:reply, Error.result(:stream_closing), state}
    else
      start_stream(state, target, key)
    end
  end

  defp start_stream(state, target, key) when map_size(state.streams) < 32 do
    args =
      {state.config.client, target, lease(state), state.config.socket, state.config.resume,
       state.telemetry}

    case DynamicSupervisor.start_child(
           RexEx.Supervisor.streams(state.config.client),
           {TerminalStream, args}
         ) do
      {:ok, pid} ->
        {:reply, {:ok, pid}, put_in(state.streams[key], {pid, Process.monitor(pid)})}

      {:error, reason} ->
        {:reply, Error.result(:stream_start_failed, reason), state}
    end
  end

  defp start_stream(state, _target, _key),
    do: {:reply, Error.result(:busy), state}

  defp update_subscriptions(state, {:ok, subscriptions}),
    do: {:reply, :ok, %{state | subscriptions: subscriptions}}

  defp update_subscriptions(state, {:error, _error} = error), do: {:reply, error, state}

  defp lease(state), do: {self(), state.epoch}

  defp valid_guard?(_state, nil), do: true
  defp valid_guard?(state, {:epoch, epoch}), do: lease(state) == epoch

  defp valid_guard?(state, {:attached, epoch, session_id}),
    do: lease(state) == epoch and MapSet.member?(state.attached, session_id)

  defp busy?(state) do
    max = state.config.max_pending

    map_size(state.pending) >= max or
      Enum.reduce(state.pending, 0, fn {_id, entry}, total -> total + map_size(entry.callers) end) >=
        max
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state) do
    {:noreply, %{state | subscriptions: Subscriptions.unsubscribe(state.subscriptions, pid, ref)}}
  end

  def handle_cast({:ack_subscription, pid, ref}, state) do
    case Subscriptions.ack(state.subscriptions, pid, ref, 1) do
      {:ok, subscriptions} -> {:noreply, %{state | subscriptions: subscriptions}}
      # A lost subscription has already sent its owner an error.
      {:error, _lost} -> {:noreply, state}
    end
  end

  @impl true
  def handle_info(:reclaim_admission, state) do
    Request.reclaim(state.admission)
    Process.send_after(self(), :reclaim_admission, 1_000)
    {:noreply, %{state | subscriptions: Subscriptions.reap(state.subscriptions)}}
  end

  def handle_info(:connect, state), do: connect(%{state | phase: :connecting})

  def handle_info({:dial_phase, pid, :handshaking}, %{dial: {pid, _ref}} = state) do
    {:noreply, %{state | phase: :handshaking}}
  end

  def handle_info({:dial_result, pid, result}, %{dial: {pid, monitor}} = state) do
    Process.demonitor(monitor, [:flush])
    connected(result, %{state | dial: nil})
  end

  def handle_info({:DOWN, monitor, :process, pid, reason}, %{dial: {pid, monitor}} = state) do
    {:noreply, disconnect(%{state | dial: nil}, {:dial_exit, reason})}
  end

  def handle_info({:attachment_wait_timeout, id, monitor}, state) do
    case get_in(state.pending, [id, :callers, monitor]) do
      nil ->
        {:noreply, state}

      {from, _mode, _timer} ->
        Process.demonitor(monitor, [:flush])
        GenServer.reply(from, Error.result(:timeout, nil, :outcome_unknown))
        {:noreply, update_in(state.pending[id].callers, &Map.delete(&1, monitor))}
    end
  end

  def handle_info({:request_timeout, id, deadline}, state) do
    case state.pending do
      %{^id => %{deadline: ^deadline}} ->
        {:noreply, finish_request(state, id, Error.result(:timeout, nil, :outcome_unknown))}

      _stale_timer ->
        {:noreply, state}
    end
  end

  def handle_info({:ready_timeout, key}, state) do
    {:noreply, finish_waiter(state, key, Error.result(:timeout, state.failure))}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    {:noreply,
     %{
       drop_request_caller(state, monitor)
       | waiters: drop_monitor(state.waiters, monitor),
         subscriptions: Subscriptions.drop_monitor(state.subscriptions, monitor),
         streams: Map.reject(state.streams, fn {_target, {_pid, ref}} -> ref == monitor end),
         forwards: Map.reject(state.forwards, fn {_pid, ref} -> ref == monitor end),
         downloads: Map.delete(state.downloads, monitor)
     }}
  end

  def handle_info(message, %{socket: socket} = state) when not is_nil(socket) do
    case state.transport.receive_message(socket, message) do
      {:ok, socket, messages} ->
        consume(%{state | socket: socket}, messages)

      {:closed, socket, messages, reason} ->
        {:noreply, state} = consume(%{state | socket: socket}, messages)
        if state.socket, do: {:noreply, disconnect(state, reason)}, else: {:noreply, state}

      {:error, reason} ->
        {:noreply, disconnect(state, reason)}

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Instrumentation.stop(state.telemetry)
    Subscriptions.fail_all(state.subscriptions, :stopped)
    if state.socket, do: state.transport.close(state.socket)
    if state.dial, do: Process.exit(elem(state.dial, 0), :kill)
    :ok
  end

  defp connect(state) do
    owner = self()
    %{transport: transport, config: config} = state

    {options, state} = dial_options(state)
    options = Map.put(options, :expected_host_id, config.endpoint.expected_host_id)

    dial =
      spawn_monitor(fn ->
        result =
          with {:ok, socket} <-
                 transport.open(config.socket, config.connect_timeout, owner, options),
               {:ok, socket} <- transport.handoff(socket, owner) do
            {:ok, socket}
          end

        send(owner, {:dial_result, self(), result})
      end)

    {:noreply, %{state | dial: dial, dial_started: System.monotonic_time(:microsecond)}}
  end

  defp dial_options(
         %{resume_candidate: %{deadline: deadline, revision: revision, token: token}} = state
       ) do
    if remaining(deadline) > 0 do
      {%{revision_range: {revision, revision}, resume_token: token},
       %{state | resume_outcome: :attempting}}
    else
      {%{revision_range: state.config.revision_range},
       %{state | resume_outcome: :expired, resume_candidate: nil}}
    end
  end

  defp dial_options(state), do: {%{revision_range: state.config.revision_range}, state}

  defp connected(result, state) do
    outcome = if match?({:ok, _socket}, result), do: :negotiated, else: :failed

    Instrumentation.emit(
      state.telemetry,
      [:connection, :dial],
      %{duration: Instrumentation.duration(state.dial_started)},
      %{outcome: outcome}
    )

    case result do
      {:ok, socket} ->
        continuation = state.transport.continuation(socket)
        state = %{state | socket: socket}

        if accepted_continuation?(state.resume_candidate, continuation) do
          activate_connection(state, continuation)
        else
          state = %{state | resume_candidate: nil, resume_outcome: :rejected}
          {:noreply, disconnect(state, :resume_identity_changed)}
        end

      {:error, reason} ->
        if state.resume_outcome == :attempting do
          state = %{state | resume_candidate: nil, resume_outcome: :rejected}
          {:noreply, disconnect(state, {:resume_attempt_failed, reason})}
        else
          {:noreply, disconnect(state, reason)}
        end
    end
  end

  defp accepted_continuation?(%{id: old_id}, %{resumed: true, id: new_id}), do: old_id == new_id
  defp accepted_continuation?(nil, %{resumed: true}), do: false
  defp accepted_continuation?(_candidate, _continuation), do: true

  defp activate_connection(state, continuation) do
    case state.transport.activate(state.socket) do
      {:ok, socket, messages} ->
        state = %{
          state
          | socket: socket,
            phase: :ready,
            contract: state.transport.contract(socket),
            continuation: continuation,
            resume_outcome: resume_outcome(state, continuation),
            resume_candidate: nil,
            failure: nil,
            epoch: state.epoch + 1,
            backoff: state.config.reconnect_min
        }

        Instrumentation.emit(state.telemetry, [:connection, :ready], %{epoch: state.epoch}, %{
          revision: state.contract.revision,
          resume: state.resume_outcome
        })

        state = Enum.reduce(Map.keys(state.waiters), state, &finish_waiter(&2, &1, :ok))
        consume(state, messages)

      {:closed, socket, _messages, reason} ->
        {:noreply, disconnect(%{state | socket: socket}, reason)}

      {:error, reason} ->
        {:noreply, disconnect(state, reason)}
    end
  end

  defp resume_outcome(%{resume_candidate: %{id: id}}, %{resumed: true, id: id}), do: :resumed
  defp resume_outcome(%{resume_outcome: :attempting}, _continuation), do: :rejected

  defp resume_outcome(%{resume_outcome: outcome}, _) when outcome in [:rejected, :expired],
    do: outcome

  defp resume_outcome(_state, _continuation), do: :fresh

  defp request(state, {{caller, _tag} = from, mode}, method, params, deadline, operation, ticket) do
    id = Integer.to_string(state.next_id)
    started = System.monotonic_time(:microsecond)

    authorize = fn -> Request.authorize(ticket, caller, deadline) end

    with :ok <- Request.valid(ticket, caller, deadline),
         {:ok, text} <- Protocol.request(id, method, params),
         {:ok, socket} <- state.transport.send_text(state.socket, text, deadline, authorize) do
      timer = request_timer(id, deadline)
      caller_limit = if match?({:attach, _}, operation), do: {id, remaining(deadline)}

      entry = %{
        callers: add_caller(%{}, from, mode, caller_limit),
        deadline: deadline,
        timer: timer,
        started: started,
        operation: operation,
        detached_session: detached_session(method, params)
      }

      state = %{
        state
        | socket: socket,
          pending: Map.put(state.pending, id, entry),
          next_id: state.next_id + 1
      }

      state =
        case operation do
          {:attach, session_id} -> put_in(state.attaching[session_id], id)
          :rpc -> state
        end

      {:noreply, state}
    else
      {:error, :expired} ->
        {:reply, Error.result(:timeout), state}

      {:error, :invalid_json} ->
        {:reply, Error.result(:invalid_payload), state}

      {:error, :message_limit_exceeded} ->
        {:reply, Error.result(:message_too_large), state}

      {:error, {:before_send, reason}} ->
        {:reply, Error.result(:disconnected, reason), disconnect(state, reason)}

      {:error, reason} ->
        {:reply, Error.result(:disconnected, reason, :outcome_unknown), disconnect(state, reason)}
    end
  end

  defp consume(state, []), do: {:noreply, state}

  defp consume(state, [message | rest]) do
    case Protocol.incoming(message) do
      {:response, id, seq, result} -> consume(complete_response(state, id, seq, result), rest)
      {:event, seq, event} -> consume(handle_event(state, seq, event), rest)
      :ignore -> consume(state, rest)
      :invalid -> {:noreply, disconnect(state, :invalid_envelope)}
    end
  end

  defp disconnect(state, reason) do
    candidate = resume_candidate(state, reason)
    if state.socket, do: state.transport.close(state.socket)

    Enum.each(state.streams, fn {_key, {pid, _monitor}} ->
      GenServer.cast(pid, :connection_lost)
    end)

    Instrumentation.emit(
      state.telemetry,
      [:connection, :disconnected],
      %{pending: map_size(state.pending)},
      %{had_socket: not is_nil(state.socket)}
    )

    result = Error.result(:disconnected, reason, :outcome_unknown)
    state = Enum.reduce(Map.keys(state.pending), state, &finish_request(&2, &1, result))

    state = %{
      state
      | socket: nil,
        phase: :disconnected,
        contract: nil,
        continuation: nil,
        resume_candidate: candidate,
        failure: reason,
        attached: MapSet.new(),
        attaching: %{},
        subscriptions: Subscriptions.fail_all(state.subscriptions, :disconnected),
        event_seq: 0
    }

    if permanently_incompatible?(reason) do
      Enum.reduce(
        Map.keys(state.waiters),
        state,
        &finish_waiter(&2, &1, handshake_error(reason))
      )
    else
      delay = div(state.backoff, 2) + :rand.uniform(max(1, div(state.backoff + 1, 2)))
      Process.send_after(self(), :connect, delay)
      %{state | backoff: min(state.backoff * 2, state.config.reconnect_max)}
    end
  end

  defp resume_candidate(
         %{
           config: %{resume: true},
           continuation: %{id: id, token: token},
           contract: %{revision: revision}
         },
         reason
       )
       when reason in [:closed, :econnreset, :econnaborted, :epipe] do
    %{
      id: id,
      token: token,
      revision: revision,
      deadline: System.monotonic_time(:millisecond) + 60_000
    }
  end

  defp resume_candidate(_state, _reason), do: nil

  @impl true
  def format_status(status) do
    status
    |> Map.update!(:state, &Map.take(&1, [:phase, :epoch, :event_seq, :resume_outcome]))
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
  end

  defp handshake_error({:handshake, {:unsupported_revision, revision}}),
    do: Error.result(:unsupported_revision, revision)

  defp handshake_error({:handshake, :no_common_revision}), do: Error.result(:unsupported_revision)

  defp handshake_error({:identity, reason}), do: Error.result(:endpoint_identity, reason)
  defp handshake_error(reason), do: Error.result(:handshake, reason)

  defp permanently_incompatible?({:identity, _reason}), do: true
  defp permanently_incompatible?({:handshake, {:unsupported_revision, _revision}}), do: true
  defp permanently_incompatible?({:handshake, :no_common_revision}), do: true
  defp permanently_incompatible?({:handshake, {:websocket_closed, 1008}}), do: true
  defp permanently_incompatible?({:upgrade, :wrong_subprotocol}), do: true
  defp permanently_incompatible?(_reason), do: false

  defp monitor_call({pid, _tag} = from, message, timeout) do
    {from, Process.monitor(pid), Process.send_after(self(), message, timeout)}
  end

  defp complete_response(state, id, seq, result) do
    case state.pending do
      %{^id => %{deadline: deadline}} ->
        if remaining(deadline) == 0 do
          finish_request(state, id, Error.result(:timeout, nil, :outcome_unknown))
        else
          finish_request(state, id, result, seq)
        end

      _unmatched ->
        state
    end
  end

  defp finish_request(state, id, result, seq \\ nil) do
    case Map.pop(state.pending, id) do
      {nil, _pending} ->
        state

      {entry, pending} ->
        Process.cancel_timer(entry.timer)

        outcome =
          case result do
            {:ok, _payload} -> :ok
            {:error, %Error{outcome: result_outcome}} -> result_outcome
          end

        Instrumentation.emit(
          state.telemetry,
          [:rpc, :stop],
          %{duration: Instrumentation.duration(entry.started), pending: map_size(pending)},
          %{operation: if(entry.operation == :rpc, do: :rpc, else: :attach), outcome: outcome}
        )

        {state, result} = track_attachment(%{state | pending: pending}, entry, result)

        Enum.each(entry.callers, fn {monitor, {from, mode, timer}} ->
          if timer, do: Process.cancel_timer(timer)
          Process.demonitor(monitor, [:flush])
          GenServer.reply(from, routed_result(result, mode, state, seq))
        end)

        state
    end
  end

  defp routed_result({:ok, _payload}, :ensure, state, _seq), do: {:ok, lease(state)}

  defp routed_result({:ok, payload}, :meta, state, seq),
    do:
      {:ok,
       %{
         payload: payload,
         seq: seq,
         lease: lease(state)
       }}

  defp routed_result(result, _mode, _state, _seq), do: result

  defp track_attachment(state, %{operation: {:attach, session_id}}, result) do
    state = %{state | attaching: Map.delete(state.attaching, session_id)}

    case result do
      {:ok,
       %{
         "client_id" => client_id,
         "view" => %{"session_id" => ^session_id, "revision" => revision}
       }}
      when is_binary(client_id) and client_id != "" and is_integer(revision) and revision >= 0 ->
        {%{state | attached: MapSet.put(state.attached, session_id)}, result}

      {:ok, _malformed} ->
        {state, Error.result(:invalid_response, :session_attach, :server_replied)}

      {:error, _error} ->
        {state, result}
    end
  end

  defp track_attachment(state, entry, {:ok, _payload} = result),
    do: {forget_attachment(state, entry), result}

  # Rex may still complete the detach, and its late reply will be ignored.
  defp track_attachment(state, entry, {:error, %Error{outcome: :outcome_unknown}} = result),
    do: {forget_attachment(state, entry), result}

  defp track_attachment(state, _entry, result), do: {state, result}

  defp forget_attachment(state, %{detached_session: session_id}) when is_binary(session_id),
    do: %{state | attached: MapSet.delete(state.attached, session_id)}

  defp forget_attachment(state, _entry), do: state

  defp detached_session(method, params)
       when method in ["session.detach", "session.destroy"] and is_map(params),
       do: Map.get(params, "session_id", Map.get(params, :session_id))

  defp detached_session(_method, _params), do: nil

  defp handle_event(state, seq, event) do
    state = track_destroyed(state, event)

    subscriptions =
      cond do
        seq != state.event_seq + 1 ->
          Subscriptions.fail_all(state.subscriptions, {:sequence_gap, state.event_seq + 1, seq})

        match?(%{"payload" => %{"type" => "event_dropped"}}, event) ->
          Subscriptions.fail_all(state.subscriptions, :server_dropped)

        true ->
          Subscriptions.deliver(state.subscriptions, event)
      end

    lost = map_size(state.subscriptions) - map_size(subscriptions)

    if lost > 0 do
      reason = if seq != state.event_seq + 1, do: :gap, else: :dropped_or_overflow

      Instrumentation.emit(state.telemetry, [:event, :loss], %{subscriptions: lost}, %{
        reason: reason
      })
    end

    %{state | subscriptions: subscriptions, event_seq: max(state.event_seq, seq)}
  end

  defp track_destroyed(state, %{
         "payload" => %{"type" => "session_destroyed", "payload" => %{"session_id" => session_id}}
       }) do
    state = %{state | attached: MapSet.delete(state.attached, session_id)}

    case state.attaching do
      %{^session_id => id} -> finish_request(state, id, Error.result(:session_closed))
      _not_attaching -> state
    end
  end

  defp track_destroyed(state, _event), do: state

  defp add_caller(callers, {pid, _tag} = from, mode, join) do
    monitor = Process.monitor(pid)

    timer =
      case join do
        {id, timeout} when is_integer(timeout) ->
          Process.send_after(self(), {:attachment_wait_timeout, id, monitor}, timeout)

        _no_join_limit ->
          nil
      end

    Map.put(callers, monitor, {from, mode, timer})
  end

  defp drop_request_caller(%{pending: pending} = state, monitor) do
    case Enum.find(pending, fn {_id, entry} -> Map.has_key?(entry.callers, monitor) end) do
      {id, %{operation: :rpc, timer: timer} = entry} ->
        Process.cancel_timer(timer)
        forget_attachment(%{state | pending: Map.delete(pending, id)}, entry)

      {id, entry} ->
        {_from, _mode, timer} = entry.callers[monitor]
        if timer, do: Process.cancel_timer(timer)
        update_in(state.pending[id].callers, &Map.delete(&1, monitor))

      nil ->
        state
    end
  end

  defp finish_waiter(state, key, result) do
    case Map.pop(state.waiters, key) do
      {nil, _waiters} ->
        state

      {{call, deadline}, waiters} ->
        result =
          if result == :ok and remaining(deadline) == 0,
            do: Error.result(:timeout),
            else: result

        reply(call, result)
        %{state | waiters: waiters}
    end
  end

  defp reply({from, monitor, timer}, result) do
    Process.cancel_timer(timer)
    Process.demonitor(monitor, [:flush])
    GenServer.reply(from, result)
  end

  defp drop_monitor(entries, monitor) do
    case Enum.find(entries, fn {_key, {{_from, ref, _timer}, _deadline}} -> ref == monitor end) do
      {key, {{_from, ^monitor, timer}, _deadline}} ->
        Process.cancel_timer(timer)
        Map.delete(entries, key)

      nil ->
        entries
    end
  end

  defp request_timer(id, deadline),
    do: Process.send_after(self(), {:request_timeout, id, deadline}, remaining(deadline))

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
