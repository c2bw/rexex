defmodule RexEx.EventsWaitTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Events, Target, Terminals}
  alias RexEx.Test.FakeTransport

  test "enforces independent credit and terminates overflow with one loss signal" do
    {client, conn, wire} = client()
    assert {:ok, slow} = Events.subscribe(client, credit: 1, buffer: 1)
    assert {:ok, fast} = Events.subscribe(client, credit: 2, buffer: 0)

    deliver(conn, wire, [event(1, "future"), event(2, "future")])
    assert_receive {:rex_ex, ^slow, {:event, %{"seq" => 1}}}
    assert_receive {:rex_ex, ^fast, {:event, %{"seq" => 1}}}
    assert_receive {:rex_ex, ^fast, {:event, %{"seq" => 2}}}
    refute_received {:rex_ex, ^slow, {:event, %{"seq" => 2}}}
    assert :ok = Events.ack(client, fast, 2)

    deliver(conn, wire, [event(3, "future")])
    assert_receive {:rex_ex, ^slow, {:error, %Error{kind: :event_loss, reason: :overflow}}}
    assert_receive {:rex_ex, ^fast, {:event, %{"seq" => 3}}}
    assert {:error, %Error{kind: :subscription_lost}} = Events.ack(client, slow)

    assert :ok = Events.unsubscribe(client, fast)
    deliver(conn, wire, [event(4, "future")])
    :sys.get_state(conn)
    refute_received {:rex_ex, ^fast, _}
  end

  test "reports sequence gaps, server drop notices and disconnects" do
    {client, conn, wire} = client()
    assert {:ok, first} = Events.subscribe(client)
    deliver(conn, wire, [event(2, "future")])
    assert_receive {:rex_ex, ^first, {:error, %Error{reason: {:sequence_gap, 1, 2}}}}

    assert {:ok, second} = Events.subscribe(client)
    deliver(conn, wire, [event(3, "event_dropped")])
    assert_receive {:rex_ex, ^second, {:error, %Error{reason: :server_dropped}}}

    assert {:ok, third} = Events.subscribe(client)
    send(conn, {:drop, wire})
    assert_receive {:rex_ex, ^third, {:error, %Error{reason: :disconnected}}}
  end

  test "snapshot subscriptions filter events at the watermark even after activation" do
    {client, conn, wire} = client()

    task =
      Task.async(fn ->
        assert {:ok, ref, %{event_seq: 2}} = Events.subscribe_session(client, "s")
        assert_receive {:rex_ex, ^ref, {:event, %{"seq" => 3}}}
        refute_received {:rex_ex, ^ref, {:event, %{"seq" => 1}}}
        refute_received {:rex_ex, ^ref, {:event, %{"seq" => 2}}}
        :ok
      end)

    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => id}}
    deliver(conn, wire, [session_event(1, "future"), response(id, attachment(), 2)])
    deliver(conn, wire, [session_event(2, "future"), session_event(3, "future")])
    assert :ok = Task.await(task)
  end

  test "a failed snapshot setup drops its priming subscription while the caller remains alive" do
    {client, conn, wire} = client()
    parent = self()

    spawn(fn ->
      result = Events.subscribe_session(client, "s")
      send(parent, {:subscription_result, self(), result})

      receive do
        :stop -> :ok
      end
    end)

    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => id}}

    send(
      conn,
      {:receive, wire,
       [
         %{
           "type" => "response",
           "id" => id,
           "seq" => 0,
           "error" => %{"code" => "fixture", "status" => 404, "message" => "fixture"}
         }
       ]}
    )

    assert_receive {:subscription_result, caller, {:error, %Error{outcome: :server_replied}}}
    assert Process.alive?(caller)
    # A new subscription reaps cancelled priming entries immediately.
    assert {:ok, ref} = Events.subscribe(client)
    assert Map.keys(:sys.get_state(conn).subscriptions) == [ref]
    send(caller, :stop)
  end

  test "subscription owners are monitored and cleaned up on death" do
    {client, conn, _wire} = client()
    parent = self()

    pid =
      spawn(fn ->
        {:ok, ref} = Events.subscribe(client)
        send(parent, {:subscribed, ref})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:subscribed, ref}, 1_000
    assert %{^ref => %{monitor: monitor}} = :sys.get_state(conn).subscriptions
    Process.exit(pid, :kill)
    send(conn, {:DOWN, monitor, :process, pid, :killed})
    refute Map.has_key?(:sys.get_state(conn).subscriptions, ref)
  end

  test "exit waiter subscribes before the initial state request and consumes an early exit event" do
    {client, conn, wire} = client()
    wait = Task.async(fn -> Terminals.wait_for_exit(client, target()) end)
    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => id}}
    deliver(conn, wire, [exit_event(1, 7), response(id, attachment(), 0)])

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.process", "id" => id}}

    deliver(conn, wire, [response(id, %{"last_exit" => nil}, 1)])
    assert {:ok, %{"exit_code" => 7}} = Task.await(wait)
    assert subscriptions_after_sweep(conn) == %{}
  end

  test "output waiter ignores a stale prefix and matches appended text" do
    {client, conn, wire} = client()

    wait =
      Task.async(fn ->
        Terminals.wait_for_output(client, target(), "marker",
          since: "stale marker",
          poll_interval: 25
        )
      end)

    attach(conn, wire)

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.format", "id" => id}}

    deliver(conn, wire, [response(id, %{"content" => "stale marker\nnoise"}, 0)])

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.process", "id" => id}}

    deliver(conn, wire, [response(id, %{"last_exit" => nil}, 0)])

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.format", "id" => id}}

    deliver(conn, wire, [response(id, %{"content" => "stale marker\nnoise\nmarker"}, 0)])
    assert {:ok, %{"content" => "stale marker\nnoise\nmarker"}} = Task.await(wait)
  end

  test "output waiter reports truncation instead of treating a partial snapshot as complete" do
    {client, conn, wire} = client()
    wait = Task.async(fn -> Terminals.wait_for_output(client, target(), "marker") end)
    attach(conn, wire)

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.format", "id" => id}}

    deliver(conn, wire, [response(id, %{"content" => "marker", "id" => 7}, 0)])
    assert {:error, %Error{kind: :truncated_snapshot}} = Task.await(wait)
  end

  test "distinguishes terminal disappearance and deadline expiration" do
    {client, conn, wire} = client()
    wait = Task.async(fn -> Terminals.wait_for_exit(client, target(), timeout: 500) end)
    attach(conn, wire)

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.process", "id" => id}}

    deliver(conn, wire, [
      response(id, %{"last_exit" => nil}, 0),
      session_event(1, "block_closed", %{"block_id" => "b"})
    ])

    assert {:error, %Error{kind: :block_closed}} = Task.await(wait)

    wait = Task.async(fn -> Terminals.wait_for_exit(client, target(), timeout: 60) end)

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.process", "id" => id}}

    deliver(conn, wire, [response(id, %{"last_exit" => nil}, 1)])
    assert {:error, %Error{kind: :timeout}} = Task.await(wait)
    assert subscriptions_after_sweep(conn) == %{}
  end

  test "an exit is reported without waiting for a stalled connection" do
    {client, conn, wire} = client()
    task = Task.async(fn -> Terminals.wait_for_exit(client, target(), timeout: 5_000) end)
    attach(conn, wire)

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.process", "id" => id}}

    deliver(conn, wire, [response(id, %{"last_exit" => nil}, 0)])
    [ref] = Map.keys(:sys.get_state(conn).subscriptions)

    # The event is already in the waiter's mailbox when the connection stalls.
    :ok = :sys.suspend(conn)
    send(task.pid, {:rex_ex, ref, {:event, exit_event(1, 7)}})
    result = Task.yield(task, 1_000)
    :ok = :sys.resume(conn)

    assert {:ok, {:ok, %{"exit_code" => 7}}} = result
  end

  # A finished wait cancels its subscription without waiting for the connection,
  # which drops it on the next sweep or when it sees the waiter exit.
  defp subscriptions_after_sweep(conn) do
    send(conn, :reclaim_admission)
    :sys.get_state(conn).subscriptions
  end

  defp client do
    client =
      start_supervised!(
        {RexEx, socket: FakeTransport.path(), transport: FakeTransport, scope_targets: false}
      )

    assert_receive {:dial, worker}
    send(worker, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end

  defp attach(conn, wire) do
    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => id}}
    deliver(conn, wire, [response(id, attachment(), 0)])
  end

  defp target, do: %Target{session_id: "s", block_id: "b"}
  defp attachment, do: %{"client_id" => "c", "view" => %{"session_id" => "s", "revision" => 1}}
  defp deliver(conn, wire, messages), do: send(conn, {:receive, wire, messages})

  defp response(id, payload, seq),
    do: %{"type" => "response", "id" => id, "seq" => seq, "payload" => payload}

  defp event(seq, name, payload \\ %{}),
    do: %{"type" => "event", "seq" => seq, "payload" => %{"type" => name, "payload" => payload}}

  defp session_event(seq, name, payload \\ %{}),
    do:
      event(seq, "session_event", %{
        "session_id" => "s",
        "event" => %{"type" => name, "payload" => payload}
      })

  defp exit_event(seq, code),
    do:
      session_event(seq, "block_event", %{
        "block_id" => "b",
        "creator_name" => "com.superlogical.terminal",
        "name" => "child_exited",
        "payload" => %{"exit_code" => code}
      })
end
