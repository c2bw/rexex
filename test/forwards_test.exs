defmodule RexEx.ForwardsTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Forwards}

  test "rejects public listening, public destinations and reverse direction before any RPC" do
    opts = [session_id: "s", destination: {"127.0.0.1", 5001}]

    for invalid <- [
          [listen: {"0.0.0.0", 0}],
          [destination: {"192.0.2.1", 5001}],
          [destination: {"localhost", 5001}],
          [direction: :remote],
          [max_connections: 33]
        ] do
      assert {:error, %Error{kind: :invalid_forward_options, outcome: :not_sent}} =
               Forwards.open(self(), Keyword.merge(opts, invalid))
    end
  end

  test "a timed-out creation closes the listener and reconciles only its own block" do
    {client, conn, wire} = connected()
    parent = self()

    spawn(fn ->
      result =
        Forwards.open(client, session_id: "s", destination: {"127.0.0.1", 5001}, timeout: 1_000)

      send(parent, {:open_result, result})

      receive do
        {:rex_ex_forward_setup, _label, _result} = cleanup -> send(parent, cleanup)
      after
        2_000 -> :ok
      end
    end)

    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => aid}}, 1_000

    reply(conn, wire, aid, %{
      "client_id" => "c",
      "view" => %{"session_id" => "s", "revision" => 1}
    })

    assert_receive {:request, ^wire,
                    %{"method" => "session.new_block", "payload" => payload, "id" => create}},
                   1_000

    %{"label" => label, "idempotency_key" => idempotency, "options" => options} = payload
    assert label == idempotency
    <<"127.0.0.1:", number::binary>> = options["client_address"]
    port = String.to_integer(number)

    assert_receive {:open_result,
                    {:error,
                     %Error{
                       kind: :timeout,
                       outcome: :outcome_unknown,
                       reason: %{label: ^label, session_id: "s"}
                     }}},
                   2_000

    assert_receive {:request, ^wire, %{"method" => "session.list_blocks", "id" => list}}, 1_000

    assert {:error, :econnrefused} =
             :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 500)

    reply(conn, wire, create, %{"block_id" => "owned"})

    reply(conn, wire, list, %{
      "blocks" => [
        %{
          "label" => label,
          "creator_name" => "com.superlogical.terminal",
          "block_id" => "foreign"
        },
        %{"label" => label, "creator_name" => "com.superlogical.tunnel", "block_id" => "owned"}
      ]
    })

    assert_receive {:request, ^wire,
                    %{
                      "method" => "block.close",
                      "payload" => %{"block_id" => "owned"},
                      "id" => close
                    }},
                   500

    reply(conn, wire, close, %{})
    assert_receive {:rex_ex_forward_setup, ^label, :ok}, 1_000
    refute_receive {:request, ^wire, _}
  end

  test "a setup expiring during attachment never sends block creation" do
    {client, _conn, wire} = connected()

    task =
      Task.async(fn ->
        Forwards.open(client, session_id: "s", destination: {"127.0.0.1", 5001}, timeout: 350)
      end)

    assert_receive {:request, ^wire, %{"method" => "session.attach"}}, 300
    assert {:error, %Error{kind: :timeout, outcome: :not_sent}} = Task.await(task)
    refute_receive {:request, ^wire, %{"method" => "session.new_block"}}
  end

  test "a burst of unrelated events does not close a forward" do
    {client, conn, wire} = connected()
    forward = open_forward(client, conn, wire)

    # Hold the owner so that it cannot free capacity between deliveries.
    :ok = :sys.suspend(forward.pid)

    events =
      for seq <- 1..60 do
        sid = if rem(seq, 2) == 0, do: "s", else: "other"
        session_event(seq, sid, "block_event", %{"block_id" => "other", "name" => "future"})
      end

    send(conn, {:receive, wire, events})
    :sys.get_state(conn)
    :ok = :sys.resume(forward.pid)
    :sys.get_state(forward.pid)
    refute_received {:rex_ex_forward, _pid, _closed}

    # Another block closing is not this forward's concern, its own block is.
    send(
      conn,
      {:receive, wire, [session_event(61, "s", "block_closed", %{"block_id" => "other"})]}
    )

    :sys.get_state(conn)
    :sys.get_state(forward.pid)
    refute_received {:rex_ex_forward, _pid, _closed}

    send(
      conn,
      {:receive, wire, [session_event(62, "s", "block_closed", %{"block_id" => "owned"})]}
    )

    pid = forward.pid
    assert_receive {:rex_ex_forward, ^pid, {:closed, :block_closed, :ok}}
  end

  test "a forward frees event capacity while request admission is full" do
    {client, conn, wire} = connected(max_queued: 1)
    %{pid: pid} = open_forward(client, conn, wire)
    [{^conn, {_timeout, 1, admission}}] = Registry.lookup(RexEx.ConnectionRegistry, client)

    :ok = :sys.suspend(pid)

    send(
      conn,
      {:receive, wire, [session_event(1, "s", "block_closed", %{"block_id" => "other"})]}
    )

    assert [%{bytes: bytes}] = Map.values(:sys.get_state(conn).subscriptions)
    assert bytes > 0

    :ok = :sys.suspend(conn)
    occupant = Task.async(fn -> RexEx.stats(client) end)
    wait_until(fn -> :ets.info(admission, :size) == 1 end)

    :ok = :sys.resume(pid)
    :sys.get_state(pid)
    :ok = :sys.resume(conn)
    assert {:ok, _stats} = Task.await(occupant)

    assert [%{bytes: 0, delivered: delivered}] =
             Map.values(:sys.get_state(conn).subscriptions)

    assert :queue.is_empty(delivered)
  end

  test "destroying the session closes its forwards" do
    {client, conn, wire} = connected()
    %{pid: pid} = open_forward(client, conn, wire)

    destroyed = fn seq, sid ->
      %{
        "type" => "event",
        "seq" => seq,
        "payload" => %{"type" => "session_destroyed", "payload" => %{"session_id" => sid}}
      }
    end

    send(conn, {:receive, wire, [destroyed.(1, "other")]})
    :sys.get_state(conn)
    :sys.get_state(pid)
    refute_received {:rex_ex_forward, _pid, _closed}

    send(conn, {:receive, wire, [destroyed.(2, "s")]})
    assert_receive {:rex_ex_forward, ^pid, {:closed, :block_closed, :ok}}
  end

  defp open_forward(client, conn, wire) do
    parent = self()

    # The test process owns the forward, so a helper answers for Rex.
    {:ok, _responder} =
      Task.start_link(fn ->
        send(parent, {:responder, self()})

        for {method, payload} <- [
              {"session.attach",
               %{"client_id" => "c", "view" => %{"session_id" => "s", "revision" => 1}}},
              {"session.new_block", %{"block_id" => "owned"}}
            ] do
          id = await_request(conn, method)
          reply(conn, wire, id, payload)
        end
      end)

    assert_receive {:responder, _pid}

    assert {:ok, forward} =
             Forwards.open(client, session_id: "s", destination: {"127.0.0.1", 5001})

    for method <- ["session.attach", "session.new_block"],
        do: assert_received({:request, ^wire, %{"method" => ^method}})

    forward
  end

  # Requests are relayed to the test process, which is blocked opening the
  # forward. Their IDs come from the connection's pending table instead.
  defp await_request(conn, method) do
    operation = if method == "session.attach", do: {:attach, "s"}, else: :rpc

    case Enum.find(:sys.get_state(conn).pending, fn {_id, entry} ->
           entry.operation == operation
         end) do
      {id, _entry} ->
        id

      nil ->
        Process.sleep(1)
        await_request(conn, method)
    end
  end

  defp wait_until(condition) do
    unless condition.() do
      Process.sleep(1)
      wait_until(condition)
    end
  end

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

  defp connected(opts \\ []) do
    alias RexEx.Test.FakeTransport

    client =
      start_supervised!({RexEx, [socket: FakeTransport.path(), transport: FakeTransport] ++ opts})

    assert_receive {:dial, dial}
    send(dial, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end

  defp reply(conn, wire, id, payload) do
    message = %{"type" => "response", "id" => id, "seq" => 0, "payload" => payload}
    send(conn, {:receive, wire, [message]})
  end
end
