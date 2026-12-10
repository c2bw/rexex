defmodule RexEx.TerminalStream do
  @moduledoc false

  use GenServer, restart: :temporary

  alias RexEx.{Control, Domain, Error, Instrumentation, Request, Subscriptions, Target}

  @subprotocol "rex.data.terminal.v1"
  @startup_timeout 5_000

  def start_link(args), do: GenServer.start_link(__MODULE__, args)

  def subscribe(client, %Target{session_id: sid, block_id: bid} = target, opts)
      when is_pid(client) and is_binary(sid) and sid != "" and is_binary(bid) and bid != "" do
    with {:ok, [epoch: epoch, deadline: deadline]} <- Target.options(client, target),
         {:ok, params} <- Domain.subscription_options(opts),
         {:ok, owner} <-
           RexEx.connection_call(
             client,
             {:stream_owner, target, epoch},
             deadline
           ),
         {:ok, ref} <-
           subscribe_owner(owner, params, deadline) do
      {:ok, {owner, ref}}
    end
  catch
    :exit, _reason -> Error.result(:client_stopped)
  end

  def subscribe(_client, _target, _opts), do: Error.result(:invalid_target)

  def ack({owner, ref}, count)
      when is_pid(owner) and is_reference(ref) and is_integer(count) and count > 0,
      do: call(owner, {:ack, ref, count})

  def ack(_subscription, _count), do: Error.result(:invalid_ack)

  def unsubscribe({owner, ref}) when is_pid(owner) and is_reference(ref) do
    case call(owner, {:unsubscribe, ref}) do
      :ok -> :ok
      _error -> GenServer.cast(owner, {:unsubscribe, self(), ref})
    end

    drain(ref)
  end

  def unsubscribe(_subscription), do: :ok

  @impl true
  def init({client, target, lease, path, resume, telemetry}) do
    Process.flag(:trap_exit, true)
    idle = Process.send_after(self(), :idle, @startup_timeout)
    Process.send_after(self(), :reap_subscriptions, 1_000)

    {:ok,
     %{
       client: client,
       target: target,
       lease: lease,
       resume: resume,
       telemetry: telemetry,
       offset: 0,
       path: path,
       idle: idle,
       subscriptions: %{},
       socket: nil,
       metadata: nil,
       started: false
     }}
  end

  @impl true
  def handle_call({:subscribe, credit, buffer, deadline, ticket}, {pid, _tag}, state) do
    with :ok <- Request.valid(ticket, pid, deadline),
         {:ok, ref, subscriptions} <-
           Subscriptions.subscribe(
             Subscriptions.reap(state.subscriptions),
             pid,
             :terminal_bytes,
             credit,
             buffer,
             false,
             ticket
           ) do
      state = %{state | subscriptions: subscriptions}

      if state.metadata do
        ready(pid, ref, state)
        {:reply, {:ok, ref}, state}
      else
        Process.cancel_timer(state.idle)
        {:reply, {:ok, ref}, state, {:continue, :open}}
      end
    else
      {:error, :expired} -> {:reply, Error.result(:timeout), state}
      {:error, _error} = error -> {:reply, error, state}
    end
  end

  def handle_call({:ack, ref, count}, {pid, _tag}, state) do
    case Subscriptions.ack(state.subscriptions, pid, ref, count) do
      {:ok, subscriptions} -> {:reply, :ok, %{state | subscriptions: subscriptions}}
      {:error, _error} = error -> {:reply, error, state}
    end
  end

  def handle_call({:unsubscribe, ref}, {pid, _tag}, state) do
    state = %{state | subscriptions: Subscriptions.unsubscribe(state.subscriptions, pid, ref)}

    if map_size(state.subscriptions) == 0,
      do: {:stop, :normal, :ok, state},
      else: {:reply, :ok, state}
  end

  @impl true
  def handle_continue(:open, state) do
    deadline = System.monotonic_time(:millisecond) + @startup_timeout

    case open(state, deadline) do
      {:ok, socket, metadata} ->
        state = %{state | socket: socket, metadata: metadata}

        Instrumentation.emit(
          state.telemetry,
          [:stream, :opened],
          %{subscriptions: map_size(state.subscriptions)},
          %{}
        )

        Enum.each(state.subscriptions, fn {ref, entry} -> ready(entry.pid, ref, state) end)
        consume(state, Control.activate(socket))

      {:error, reason} ->
        stop(state, reason)
    end
  end

  def handle_continue(:resume, state) do
    old = state.metadata
    timeout = min(old.grace, @startup_timeout)

    case Control.resume_data(state.path, timeout, old.token, state.offset) do
      {:ok, socket, %{channel_nonce: nonce} = metadata} when nonce == old.channel_nonce ->
        state = %{state | socket: socket, metadata: metadata}

        Enum.each(state.subscriptions, fn {ref, entry} ->
          send(entry.pid, {:rex_ex, ref, {:resumed, %{offset: state.offset}}})
        end)

        consume_resumed(state, Control.activate(socket))

      {:ok, socket, _metadata} ->
        Control.close(socket)
        stop(state, :resume_identity_changed)

      {:error, reason} ->
        stop(state, {:resume_failed, reason})
    end
  end

  @impl true
  def handle_cast({:unsubscribe, pid, ref}, state) do
    state = %{state | subscriptions: Subscriptions.unsubscribe(state.subscriptions, pid, ref)}

    if map_size(state.subscriptions) == 0,
      do: {:stop, :normal, state},
      else: {:noreply, state}
  end

  def handle_cast(:connection_lost, state), do: stop(state, :control_disconnected)

  @impl true
  def handle_info(:idle, %{subscriptions: subscriptions} = state)
      when map_size(subscriptions) == 0,
      do: {:stop, :normal, state}

  def handle_info(:reap_subscriptions, state) do
    Process.send_after(self(), :reap_subscriptions, 1_000)
    subscriptions = Subscriptions.reap(state.subscriptions)
    next = %{state | subscriptions: subscriptions}

    if state.metadata, do: continue_or_stop(next), else: {:noreply, next}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    continue_or_stop(%{
      state
      | subscriptions: Subscriptions.drop_monitor(state.subscriptions, monitor)
    })
  end

  def handle_info(message, %{socket: socket} = state) when not is_nil(socket),
    do: consume(state, Control.receive_message(socket, message))

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Subscriptions.fail_all(state.subscriptions, :stopped)
    if state.socket, do: Control.close(state.socket)
    :ok
  end

  @impl true
  def format_status(status) do
    status
    |> Map.update!(:state, &Map.take(&1, [:started, :offset]))
    |> Map.replace(:message, :redacted)
    |> Map.replace(:log, [])
  end

  defp open(%{target: %Target{session_id: sid, block_id: bid}} = state, deadline) do
    params = %{"block_id" => bid, "data_ref_id" => "terminal", "subprotocol" => @subprotocol}

    with {:ok, %{"ticket" => ticket}} when is_binary(ticket) <-
           Domain.attached(state.client, sid, "data.connect", params,
             epoch: state.lease,
             deadline: deadline
           ),
         {:ok, <<_::128>> = decoded} <- Base.url_decode64(ticket, padding: false),
         timeout when timeout > 0 <- deadline - System.monotonic_time(:millisecond) do
      Control.open_data(state.path, timeout, decoded)
    else
      {:error, %Error{kind: kind}} -> {:error, {:ticket_request_failed, kind}}
      timeout when is_integer(timeout) -> {:error, :timeout}
      _invalid_ticket -> {:error, :invalid_ticket}
    end
  end

  defp consume(state, {:ok, socket, chunks}),
    do: continue_or_stop(deliver(%{state | socket: socket}, chunks))

  defp consume(state, {:closed, socket, chunks, reason}),
    do: stop(deliver(%{state | socket: socket}, chunks), reason)

  defp consume(%{resume: true, metadata: %{grace: grace}} = state, {:error, reason})
       when grace > 0 and reason in [:closed, :econnreset, :econnaborted, :epipe] do
    if state.socket, do: Control.close(state.socket)
    {:noreply, %{state | socket: nil}, {:continue, :resume}}
  end

  defp consume(state, {:error, reason}), do: stop(state, reason)
  defp consume(state, :unknown), do: {:noreply, state}

  defp consume_resumed(state, {:error, reason}), do: stop(state, {:resume_failed, reason})
  defp consume_resumed(state, result), do: consume(state, result)

  defp deliver(state, []), do: state

  defp deliver(state, chunks) do
    subscriptions = Enum.reduce(chunks, state.subscriptions, &Subscriptions.deliver_bytes(&2, &1))
    lost = map_size(state.subscriptions) - map_size(subscriptions)

    if lost > 0,
      do: Instrumentation.emit(state.telemetry, [:stream, :overflow], %{subscriptions: lost}, %{})

    offset = Enum.reduce(chunks, state.offset, &(byte_size(&1) + &2))
    %{state | subscriptions: subscriptions, started: true, offset: offset}
  end

  defp continue_or_stop(%{subscriptions: subscriptions} = state)
       when map_size(subscriptions) == 0,
       do: {:stop, :normal, state}

  defp continue_or_stop(state), do: {:noreply, state}

  defp stop(state, reason) do
    Instrumentation.emit(
      state.telemetry,
      [:stream, :loss],
      %{subscriptions: map_size(state.subscriptions)},
      %{}
    )

    subscriptions = Subscriptions.fail_all(state.subscriptions, reason)
    {:stop, :normal, %{state | subscriptions: subscriptions}}
  end

  defp ready(pid, ref, state) do
    offset = if state.started, do: :live, else: :beginning

    send(
      pid,
      {:rex_ex, ref, {:ready, %{channel_nonce: state.metadata.channel_nonce, starts_at: offset}}}
    )
  end

  defp subscribe_owner(owner, params, deadline) do
    ticket = Request.ticket()

    message =
      {:subscribe, Map.get(params, "credit", 8), Map.get(params, "buffer", 32), deadline, ticket}

    try do
      GenServer.call(owner, message, Request.remaining(deadline))
    catch
      :exit, {:timeout, _call} ->
        Request.cancel(ticket)
        Error.result(:timeout)

      :exit, _reason ->
        Error.result(:stream_closed)
    end
  end

  defp call(pid, request) do
    GenServer.call(pid, request, @startup_timeout * 2)
  catch
    :exit, _reason -> Error.result(:stream_closed)
  end

  defp drain(ref) do
    receive do
      {:rex_ex, ^ref, _delivery} -> drain(ref)
    after
      0 -> :ok
    end
  end
end
