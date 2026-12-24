defmodule RexEx.Subscriptions do
  @moduledoc false

  alias RexEx.Error

  @max_subscriptions 128
  @max_bytes 2 * 1_048_576

  def subscribe(subscriptions, pid, scope, credit, buffer, priming, ticket \\ nil) do
    if map_size(subscriptions) < @max_subscriptions do
      ref = make_ref()

      entry = %{
        pid: pid,
        monitor: Process.monitor(pid),
        scope: scope,
        credit: credit,
        buffer: buffer,
        priming: priming,
        ticket: ticket,
        watermark: 0,
        bytes: 0,
        waiting: :queue.new(),
        delivered: :queue.new()
      }

      {:ok, ref, Map.put(subscriptions, ref, entry)}
    else
      Error.result(:busy)
    end
  end

  def activate(subscriptions, pid, ref, watermark) do
    case subscriptions do
      %{^ref => %{pid: ^pid, priming: true} = entry} ->
        entry = drop_snapshot_events(entry, watermark)

        {:ok,
         Map.put(subscriptions, ref, flush(ref, %{entry | priming: false, watermark: watermark}))}

      _missing ->
        Error.result(:subscription_lost)
    end
  end

  def ack(subscriptions, pid, ref, count) do
    case subscriptions do
      %{^ref => %{pid: ^pid, priming: false} = entry} ->
        if count <= :queue.len(entry.delivered) do
          entry = acknowledge(entry, count)
          {:ok, Map.put(subscriptions, ref, flush(ref, entry))}
        else
          Error.result(:invalid_ack)
        end

      _missing ->
        Error.result(:subscription_lost)
    end
  end

  def unsubscribe(subscriptions, pid, ref) do
    case subscriptions do
      %{^ref => %{pid: ^pid} = entry} ->
        Process.demonitor(entry.monitor, [:flush])
        Map.delete(subscriptions, ref)

      _missing ->
        subscriptions
    end
  end

  def drop_monitor(subscriptions, monitor) do
    Map.reject(subscriptions, fn {_ref, entry} -> entry.monitor == monitor end)
  end

  def reap(subscriptions) do
    Map.reject(subscriptions, fn {_ref, entry} -> cancelled?(entry) end)
  end

  defp cancelled?(entry) do
    if RexEx.Request.cancelled?(entry.ticket) do
      Process.demonitor(entry.monitor, [:flush])
      true
    else
      false
    end
  end

  def deliver(subscriptions, event) do
    distribute(subscriptions, {:event, event}, :erlang.external_size(event), fn entry ->
      event["seq"] > entry.watermark and matches?(entry.scope, event)
    end)
  end

  def deliver_bytes(subscriptions, binary) do
    distribute(subscriptions, {:data, binary}, byte_size(binary), fn _entry -> true end)
  end

  defp distribute(subscriptions, delivery, size, matches?) do
    Enum.reduce(subscriptions, %{}, fn {ref, entry}, next ->
      cond do
        cancelled?(entry) ->
          next

        not matches?.(entry) ->
          Map.put(next, ref, entry)

        entry.bytes + size > @max_bytes ->
          fail(ref, entry, :overflow)
          next

        not entry.priming and :queue.len(entry.delivered) < entry.credit ->
          Map.put(
            next,
            ref,
            send_delivery(ref, %{entry | bytes: entry.bytes + size}, delivery, size)
          )

        :queue.len(entry.waiting) < entry.buffer ->
          waiting = :queue.in({delivery, size}, entry.waiting)
          Map.put(next, ref, %{entry | waiting: waiting, bytes: entry.bytes + size})

        true ->
          fail(ref, entry, :overflow)
          next
      end
    end)
  end

  def fail_all(subscriptions, reason) do
    Enum.each(subscriptions, fn {ref, entry} -> fail(ref, entry, reason) end)
    %{}
  end

  defp fail(ref, entry, reason) do
    Process.demonitor(entry.monitor, [:flush])

    unless entry.priming do
      kind = if entry.scope == :terminal_bytes, do: :stream_loss, else: :event_loss
      send(entry.pid, {:rex_ex, ref, {:error, %Error{kind: kind, reason: reason}}})
    end
  end

  defp drop_snapshot_events(entry, watermark) do
    case :queue.out(entry.waiting) do
      {{:value, {{:event, %{"seq" => seq}}, size}}, waiting} when seq <= watermark ->
        drop_snapshot_events(%{entry | waiting: waiting, bytes: entry.bytes - size}, watermark)

      _remaining ->
        entry
    end
  end

  defp acknowledge(entry, 0), do: entry

  defp acknowledge(entry, count) do
    {{:value, size}, delivered} = :queue.out(entry.delivered)
    acknowledge(%{entry | delivered: delivered, bytes: entry.bytes - size}, count - 1)
  end

  defp flush(ref, entry) do
    if :queue.len(entry.delivered) < entry.credit do
      case :queue.out(entry.waiting) do
        {{:value, {delivery, size}}, waiting} ->
          flush(ref, send_delivery(ref, %{entry | waiting: waiting}, delivery, size))

        {:empty, _waiting} ->
          entry
      end
    else
      entry
    end
  end

  defp send_delivery(ref, entry, delivery, size) do
    send(entry.pid, {:rex_ex, ref, delivery})
    %{entry | delivered: :queue.in(size, entry.delivered)}
  end

  defp matches?(:all, _event), do: true

  defp matches?({:session, sid}, %{"payload" => %{"payload" => %{"session_id" => sid}}}), do: true

  defp matches?({:session, sid}, %{
         "payload" => %{"payload" => %{"session" => %{"session_id" => sid}}}
       }),
       do: true

  defp matches?({:closures, sid}, %{
         "payload" => %{"type" => "session_destroyed", "payload" => %{"session_id" => sid}}
       }),
       do: true

  defp matches?({:closures, sid}, %{
         "payload" => %{
           "type" => "session_event",
           "payload" => %{"session_id" => sid, "event" => %{"type" => "block_closed"}}
         }
       }),
       do: true

  defp matches?({:target, sid, _bid}, %{
         "payload" => %{"type" => "session_destroyed", "payload" => %{"session_id" => sid}}
       }),
       do: true

  defp matches?(
         {:target, sid, bid},
         %{
           "payload" => %{
             "type" => "session_event",
             "payload" => %{
               "session_id" => sid,
               "event" => %{"type" => "block_closed", "payload" => %{"block_id" => bid}}
             }
           }
         }
       ),
       do: true

  defp matches?(
         {:target, sid, bid},
         %{
           "payload" => %{
             "type" => "session_event",
             "payload" => %{
               "session_id" => sid,
               "event" => %{
                 "type" => "block_event",
                 "payload" => %{"block_id" => bid, "name" => "child_exited"} = block
               }
             }
           }
         }
       ),
       do:
         Map.get(block, "creator_name", "com.superlogical.terminal") ==
           "com.superlogical.terminal"

  defp matches?(_scope, _event), do: false
end
