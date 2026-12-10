defmodule RexEx.EventStreamTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Event, Events, Target}
  alias RexEx.Test.FakeTransport

  describe "Event.from_envelope/1" do
    test "decodes block_event, session_event, top-level events, and preserves raw" do
      block_env = %{
        "type" => "event",
        "seq" => 14,
        "payload" => %{
          "type" => "session_event",
          "payload" => %{
            "session_id" => "s1",
            "event" => %{
              "type" => "block_event",
              "payload" => %{
                "block_id" => "b1",
                "creator_name" => "com.superlogical.terminal",
                "name" => "child_exited",
                "payload" => %{"exit_code" => 0}
              }
            }
          }
        }
      }

      assert {:ok,
              %Event{
                seq: 14,
                type: "session_event",
                session_id: "s1",
                block_id: "b1",
                session_event: "block_event",
                creator_name: "com.superlogical.terminal",
                block_event: "child_exited",
                payload: %{"exit_code" => 0},
                raw: ^block_env
              } = ev} = Event.from_envelope(block_env)

      assert Event.matches_session?(ev, "s1")
      refute Event.matches_session?(ev, "s2")
      assert Event.matches_target?(ev, %Target{session_id: "s1", block_id: "b1"})
      refute Event.matches_target?(ev, %Target{session_id: "s1", block_id: "b2"})

      closed_env = %{
        "type" => "event",
        "seq" => 15,
        "payload" => %{
          "type" => "session_event",
          "payload" => %{
            "session_id" => "s1",
            "event" => %{"type" => "block_closed", "payload" => %{"block_id" => "b1"}}
          }
        }
      }

      assert {:ok,
              %Event{
                seq: 15,
                type: "session_event",
                session_id: "s1",
                block_id: "b1",
                session_event: "block_closed",
                block_event: nil,
                payload: %{"block_id" => "b1"}
              }} = Event.from_envelope(closed_env)

      destroyed_env = %{
        "type" => "event",
        "seq" => 16,
        "payload" => %{"type" => "session_destroyed", "payload" => %{"session_id" => "s1"}}
      }

      assert {:ok,
              %Event{
                seq: 16,
                type: "session_destroyed",
                session_id: "s1",
                block_id: nil,
                session_event: nil,
                payload: %{"session_id" => "s1"}
              }} = Event.from_envelope(destroyed_env)

      created_env = %{
        "type" => "event",
        "seq" => 17,
        "payload" => %{
          "type" => "session_created",
          "payload" => %{"session" => %{"session_id" => "s2"}}
        }
      }

      assert {:ok, %Event{type: "session_created", session_id: "s2"}} =
               Event.from_envelope(created_env)

      unknown_env = %{
        "type" => "event",
        "seq" => 18,
        "payload" => %{"type" => "future_vendor_event", "payload" => %{"x" => 1}}
      }

      assert {:ok, %Event{type: "future_vendor_event", payload: %{"x" => 1}}} =
               Event.from_envelope(unknown_env)
    end

    test "rejects malformed envelopes" do
      assert {:error, %Error{kind: :invalid_event, outcome: :server_replied}} =
               Event.from_envelope(%{"type" => "response", "seq" => 1})

      assert {:error, %Error{kind: :invalid_event}} =
               Event.from_envelope(%{
                 "type" => "event",
                 "seq" => -1,
                 "payload" => %{"type" => "x"}
               })

      assert {:error, %Error{kind: :invalid_event}} = Event.from_envelope(%{})
    end
  end

  describe "Events.stream/2" do
    test "is lazy, acknowledges deliveries with credit: 1, and cleans up on halt" do
      {client, conn, wire} = client()

      stream = Events.stream(client, credit: 1, buffer: 2, idle_timeout: 500)
      assert map_size(:sys.get_state(conn).subscriptions) == 0

      task = Task.async(fn -> Enum.take(stream, 3) end)
      wait_until_subscribed(conn, 1)

      deliver(conn, wire, [event(1, "custom_a"), event(2, "custom_b"), event(3, "custom_c")])

      assert [
               {:event, %Event{seq: 1, type: "custom_a"}},
               {:event, %Event{seq: 2, type: "custom_b"}},
               {:event, %Event{seq: 3, type: "custom_c"}}
             ] = Task.await(task)

      assert map_size(:sys.get_state(conn).subscriptions) == 0
    end

    test "emits explicit {:gap, overflow} when buffer is exceeded" do
      {client, conn, wire} = client()

      task =
        Task.async(fn ->
          Events.stream(client, credit: 1, buffer: 0, idle_timeout: 500) |> Enum.to_list()
        end)

      wait_until_subscribed(conn, 1)
      deliver(conn, wire, [event(1, "custom_a"), event(2, "custom_b")])

      assert [
               {:event, %Event{seq: 1, type: "custom_a"}},
               {:gap, %Error{kind: :event_loss, reason: :overflow}}
             ] = Task.await(task)

      assert map_size(:sys.get_state(conn).subscriptions) == 0
    end

    test "supports session_id snapshots and watermark filtering" do
      {client, conn, wire} = client()

      task =
        Task.async(fn ->
          Events.stream(client, session_id: "s1", idle_timeout: 500)
          |> Enum.take(2)
        end)

      assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => id}}

      deliver(conn, wire, [
        session_event(1, "s1", "session_view_changed", %{"revision" => 1}),
        response(
          id,
          %{"client_id" => "c1", "view" => %{"session_id" => "s1", "revision" => 1}},
          2
        )
      ])

      deliver(conn, wire, [
        session_event(2, "s1", "session_view_changed", %{"revision" => 1}),
        session_event(3, "s1", "session_label_changed", %{"label" => "renamed"})
      ])

      assert [
               {:snapshot, %{client_id: "c1", event_seq: 2}},
               {:event,
                %Event{
                  seq: 3,
                  session_id: "s1",
                  session_event: "session_label_changed",
                  payload: %{"label" => "renamed"}
                }}
             ] = Task.await(task)

      assert map_size(:sys.get_state(conn).subscriptions) == 0
    end

    test "emits explicit {:gap, error} on sequence gap, server drop, or disconnect and halts" do
      {client, conn, wire} = client()

      task =
        Task.async(fn ->
          Events.stream(client, idle_timeout: 500) |> Enum.to_list()
        end)

      wait_until_subscribed(conn, 1)
      deliver(conn, wire, [event(2, "future")])

      assert [{:gap, %Error{kind: :event_loss, reason: {:sequence_gap, 1, 2}}}] =
               Task.await(task)

      task2 =
        Task.async(fn ->
          Events.stream(client, idle_timeout: 500) |> Enum.to_list()
        end)

      wait_until_subscribed(conn, 1)
      deliver(conn, wire, [event(3, "event_dropped")])

      assert [{:gap, %Error{kind: :event_loss, reason: :server_dropped}}] = Task.await(task2)

      task3 =
        Task.async(fn ->
          Events.stream(client, idle_timeout: 500) |> Enum.to_list()
        end)

      wait_until_subscribed(conn, 1)
      send(conn, {:drop, wire})

      assert [{:gap, %Error{kind: :event_loss, reason: :disconnected}}] = Task.await(task3)
      assert map_size(:sys.get_state(conn).subscriptions) == 0
    end

    test "emits stream_timeout when idle and supports decode: false and invalid options" do
      {client, conn, wire} = client()

      assert [{:error, %Error{kind: :invalid_options}}] =
               Events.stream(client, idle_timeout: 0) |> Enum.to_list()

      assert [{:error, %Error{kind: :stream_timeout}}] =
               Events.stream(client, idle_timeout: 30) |> Enum.to_list()

      assert map_size(:sys.get_state(conn).subscriptions) == 0

      task =
        Task.async(fn ->
          Events.stream(client, decode: false, idle_timeout: 500) |> Enum.take(1)
        end)

      wait_until_subscribed(conn, 1)
      raw = event(1, "raw_test")
      deliver(conn, wire, [raw])
      assert [{:event, ^raw}] = Task.await(task)
    end

    test "long-lived consumer halting early cleans up subscription, monitor, and mailbox" do
      {client, conn, wire} = client()
      parent = self()

      consumer =
        spawn_link(fn ->
          items = Events.stream(client, idle_timeout: 500) |> Enum.take(1)
          send(parent, {:halted, items})

          receive do
            {:check_mailbox, from} ->
              receive do
                msg -> send(from, {:leaked, msg})
              after
                30 -> send(from, :mailbox_clean)
              end
          end
        end)

      wait_until_subscribed(conn, 1)
      deliver(conn, wire, [event(1, "first"), event(2, "after_halt")])
      assert_receive {:halted, [{:event, %Event{seq: 1, type: "first"}}]}
      assert Process.alive?(consumer)
      assert map_size(:sys.get_state(conn).subscriptions) == 0

      deliver(conn, wire, [event(3, "later")])
      :sys.get_state(conn)
      send(consumer, {:check_mailbox, self()})
      assert_receive :mailbox_clean
    end

    test "unsubscribe cleans up via admission-free fallback when control mailbox is saturated" do
      client =
        start_supervised!(
          {RexEx,
           socket: FakeTransport.path(), transport: FakeTransport, max_pending: 1, max_queued: 1},
          id: make_ref()
        )

      assert_receive {:dial, worker}
      send(worker, {:open, :ok})
      assert :ok = RexEx.await_ready(client)
      assert_receive {:activated, conn, wire}

      assert {:ok, ref} = Events.subscribe(client)
      assert map_size(:sys.get_state(conn).subscriptions) == 1

      # Saturate the single admission slot by suspending conn and starting a queued call
      :sys.suspend(conn)
      blocker = Task.async(fn -> RexEx.call(client, "slow.op", %{}, timeout: 1_000) end)

      # Wait until blocker has taken the single admission slot and enqueued in conn's mailbox
      wait_until_queued(conn, 1)

      # Unsubscribe must still succeed via admission-free cast fallback
      assert :ok = Events.unsubscribe(client, ref)
      :sys.resume(conn)

      assert_receive {:request, ^wire, %{"method" => "slow.op", "id" => id}}
      deliver(conn, wire, [response(id, %{}, 1)])
      assert {:ok, %{}} = Task.await(blocker)
      assert map_size(:sys.get_state(conn).subscriptions) == 0
    end
  end

  defp wait_until_queued(conn, count) do
    case :erlang.process_info(conn, :message_queue_len) do
      {:message_queue_len, n} when n >= count ->
        :ok

      _other ->
        Process.sleep(5)
        wait_until_queued(conn, count)
    end
  end

  defp client do
    client = start_supervised!({RexEx, socket: FakeTransport.path(), transport: FakeTransport})
    assert_receive {:dial, worker}
    send(worker, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end

  defp wait_until_subscribed(conn, count) do
    if map_size(:sys.get_state(conn).subscriptions) < count do
      Process.sleep(5)
      wait_until_subscribed(conn, count)
    end
  end

  defp deliver(conn, wire, messages), do: send(conn, {:receive, wire, messages})

  defp event(seq, type),
    do: %{"type" => "event", "seq" => seq, "payload" => %{"type" => type, "payload" => %{}}}

  defp session_event(seq, sid, type, payload) do
    %{
      "type" => "event",
      "seq" => seq,
      "payload" => %{
        "type" => "session_event",
        "payload" => %{"session_id" => sid, "event" => %{"type" => type, "payload" => payload}}
      }
    }
  end

  defp response(id, payload, seq),
    do: %{"type" => "response", "id" => id, "seq" => seq, "payload" => payload}
end
