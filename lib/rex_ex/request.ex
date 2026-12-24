defmodule RexEx.Request do
  @moduledoc false

  alias RexEx.Error

  def now, do: System.monotonic_time(:millisecond)
  def remaining(deadline), do: max(deadline - now(), 0)

  def deadline(client, timeout \\ nil, entered \\ now()) do
    with {:ok, {_pid, default, _limit, _counter}} <- lookup(client),
         do: {:ok, entered + (timeout || default)}
  end

  def call(client, message, deadline, entered, authorization) do
    with {:ok, {pid, default, limit, counter}} <- lookup(client),
         deadline = deadline || entered + default,
         :ok <- time_left(deadline),
         {:ok, reservation} <- admit(counter, limit) do
      ticket = authorization || ticket()
      dispatch(pid, {:admitted, message, deadline, ticket, reservation}, deadline, ticket)
    end
  catch
    :error, :badarg -> Error.result(:client_stopped)
  end

  defp dispatch(pid, message, deadline, ticket) do
    GenServer.call(pid, message, remaining(deadline))
  catch
    :exit, {:timeout, _call} -> Error.result(:timeout, nil, abandon(ticket))
    :exit, _reason -> Error.result(:client_stopped, nil, abandon(ticket))
  end

  # The connection owns the slot after enqueue, including after caller timeout.
  # Releasing it from the caller would allow abandoned messages to pile up.
  def release(table, reservation), do: :ets.delete_object(table, reservation)

  def reclaim(table) do
    # Runs on the connection process, never while it is blocked in a send.
    for {_slot, caller, _id} = reservation <- :ets.tab2list(table),
        not Process.alive?(caller),
        do: release(table, reservation)
  end

  def ticket(owner \\ self()), do: {:atomics.new(1, []), owner}

  def valid(ticket, caller, deadline) do
    if remaining(deadline) > 0 and Process.alive?(caller) and
         available?(ticket),
       do: :ok,
       else: {:error, :expired}
  end

  def authorize(ticket, caller, deadline) do
    with :ok <- valid(ticket, caller, deadline),
         :ok <- claim(ticket) do
      {:ok, max(remaining(deadline), 1)}
    end
  end

  defp available?(nil), do: true

  defp available?({ticket, owner}),
    do: Process.alive?(owner) and :atomics.get(ticket, 1) == 0

  defp claim(nil), do: :ok

  defp claim({ticket, _owner}) do
    case :atomics.compare_exchange(ticket, 1, 0, 1) do
      :ok -> :ok
      _cancelled -> {:error, :expired}
    end
  end

  def abandon({ticket, _owner}) do
    case :atomics.compare_exchange(ticket, 1, 0, 2) do
      :ok -> :not_sent
      1 -> :outcome_unknown
      _cancelled -> :not_sent
    end
  end

  def cancelled?(nil), do: false
  def cancelled?({ticket, _owner}), do: :atomics.get(ticket, 1) == 2

  def cancel({ticket, _owner}), do: :atomics.put(ticket, 1, 2)

  def cast_unsubscribe(client, ref) when is_reference(ref),
    do: cast(client, {:unsubscribe, self(), ref})

  # Bypasses admission. Subscription credit already bounds these messages, since
  # each delivery is acknowledged once.
  def cast_ack(client, ref) when is_reference(ref),
    do: cast(client, {:ack_subscription, self(), ref})

  defp cast(client, message) do
    case lookup(client) do
      {:ok, {pid, _default, _limit, _counter}} ->
        GenServer.cast(pid, message)

      _stopped ->
        :ok
    end
  end

  defp admit(table, limit) do
    caller = self()
    id = make_ref()

    if :ets.info(table, :size) >= limit do
      Error.result(:busy)
    else
      first = :erlang.phash2(caller, limit)
      find_slot(table, caller, id, first, limit, limit)
    end
  end

  defp find_slot(_table, _caller, _id, _slot, _limit, 0), do: Error.result(:busy)

  defp find_slot(table, caller, id, slot, limit, tries) do
    reservation = {slot, caller, id}

    if :ets.insert_new(table, reservation),
      do: {:ok, reservation},
      else: find_slot(table, caller, id, rem(slot + 1, limit), limit, tries - 1)
  end

  defp time_left(deadline) do
    if remaining(deadline) > 0, do: :ok, else: Error.result(:timeout)
  end

  defp lookup(client) when is_pid(client) and node(client) == node() do
    case Registry.lookup(RexEx.ConnectionRegistry, client) do
      [{pid, {default, limit, counter}}] -> {:ok, {pid, default, limit, counter}}
      [] -> Error.result(if(Process.alive?(client), do: :not_ready, else: :client_stopped))
    end
  end

  defp lookup(_client), do: Error.result(:invalid_client)
end
