defmodule RexEx.ConnectionTest do
  use ExUnit.Case, async: true

  alias RexEx.Error
  alias RexEx.Test.{ControlServer, FakeTransport}

  test "readiness has its own deadline while a handshake is pending" do
    client = start_client()
    assert_receive {:dial, worker}
    assert %{phase: :handshaking} = RexEx.connection_status(client)

    assert {:error, %Error{kind: :timeout, outcome: :not_sent}} =
             RexEx.await_ready(client, timeout: 20)

    assert {:error, %Error{kind: :not_ready}} = RexEx.Server.version(client)
    send(worker, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
  end

  test "rejects an incompatible handshake without dialing again" do
    client = start_client()
    assert_receive {:dial, worker}
    send(worker, {:open, {:error, {:handshake, {:unsupported_revision, 30}}}})
    assert {:error, %Error{kind: :unsupported_revision}} = RexEx.await_ready(client)
    refute_receive {:dial, _pid}
  end

  test "correlates out-of-order replies and limits in-flight calls" do
    {client, conn, ref} = connected(max_pending: 2)
    a = Task.async(fn -> RexEx.call(client, "server.version") end)
    assert_receive {:request, ^ref, %{"id" => aid, "method" => "server.version"}}
    b = Task.async(fn -> RexEx.Server.status(client) end)
    assert_receive {:request, ^ref, %{"id" => bid, "method" => "server.status"}}
    assert aid != bid
    assert {:error, %Error{kind: :busy, outcome: :not_sent}} = RexEx.Server.version(client)
    send(conn, {:receive, ref, [response(bid, %{"b" => 2}), response(aid, %{"a" => 1})]})
    assert {:ok, %{"a" => 1}} = Task.await(a)
    assert {:ok, %{"b" => 2}} = Task.await(b)
    assert %{pending: pending} = :sys.get_state(conn)
    assert pending == %{}
  end

  test "control status redacts credentials and pending RPC arguments" do
    {client, conn, wire} = connected()
    secret = "synthetic-token-for-redaction"
    terminal = "synthetic-terminal-text-for-redaction"
    :sys.replace_state(conn, &Map.put(&1, :continuation, %{token: RexEx.Secret.wrap(secret)}))

    task =
      Task.async(fn ->
        RexEx.call(client, "com.superlogical.terminal.write", %{"args" => %{"data" => terminal}})
      end)

    assert_receive {:request, ^wire, %{"id" => id}}
    status = inspect(:sys.get_status(conn), limit: :infinity, printable_limit: :infinity)
    refute String.contains?(status, [secret, terminal])
    send(conn, {:receive, wire, [response(id, %{})]})
    assert {:ok, %{}} = Task.await(task)
  end

  test "does not route late responses or keep entries for timed-out and dead callers" do
    {client, conn, ref} = connected(max_pending: 1)
    first = Task.async(fn -> RexEx.call(client, "server.version", nil, timeout: 25) end)
    assert_receive {:request, ^ref, %{"id" => old}}
    assert {:error, %Error{kind: :timeout, outcome: :outcome_unknown}} = Task.await(first)

    dead = spawn(fn -> RexEx.Server.version(client) end)
    assert_receive {:request, ^ref, %{"id" => _dead_id}}
    %{pending: pending} = :sys.get_state(conn)
    [{id, %{callers: callers}}] = Map.to_list(pending)
    [monitor] = Map.keys(callers)
    Process.exit(dead, :kill)
    # The real monitor and this duplicate signal are both safe in either order.
    send(conn, {:DOWN, monitor, :process, dead, :killed})
    assert %{pending: %{}} = :sys.get_state(conn)
    refute Map.has_key?(:sys.get_state(conn).pending, id)

    next = Task.async(fn -> RexEx.call(client, "server.version") end)
    assert_receive {:request, ^ref, %{"id" => id}}

    send(
      conn,
      {:receive, ref, [response(old, %{"wrong" => true}), response(id, %{"right" => true})]}
    )

    assert {:ok, %{"right" => true}} = Task.await(next)
  end

  test "fails sent calls after loss and opens a fresh epoch without replay" do
    {client, conn, ref} = connected()
    request = Task.async(fn -> RexEx.call(client, "server.version") end)
    assert_receive {:request, ^ref, %{"id" => _id}}
    send(conn, {:drop, ref})
    assert {:error, %Error{kind: :disconnected, outcome: :outcome_unknown}} = Task.await(request)
    assert_receive {:closed, ^ref}
    assert_receive {:dial, worker}
    assert {:error, %Error{kind: :not_ready, outcome: :not_sent}} = RexEx.Server.status(client)
    send(worker, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert %{epoch: 2, phase: :ready} = RexEx.connection_status(client)
    refute_receive {:request, _, _}
  end

  test "disconnects on malformed protocol envelopes" do
    {client, conn, ref} = connected()
    request = Task.async(fn -> RexEx.call(client, "server.version") end)
    assert_receive {:request, ^ref, %{"id" => id}}
    send(conn, {:receive, ref, [%{"type" => "response", "id" => id}]})
    assert {:error, %Error{kind: :disconnected, reason: :invalid_envelope}} = Task.await(request)
  end

  test "drops expired and dead queued mutations before sending" do
    {client, conn, wire} = connected()
    assert :ok = :sys.suspend(conn)

    try do
      assert {:error, %Error{kind: :timeout, outcome: :not_sent}} =
               RexEx.call(client, "session.destroy", %{"session_id" => "expired"}, timeout: 25)

      {caller, monitor} =
        spawn_monitor(fn -> RexEx.call(client, "session.destroy", %{"session_id" => "dead"}) end)

      eventually(fn ->
        {:messages, messages} = Process.info(conn, :messages)
        assert Enum.any?(messages, &match?({:"$gen_call", {^caller, _}, _}, &1))
      end)

      Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, :killed}
    after
      :sys.resume(conn)
    end

    assert {:ok, %{queued_calls: 0, pending: 0}} = RexEx.stats(client)
    refute_receive {:request, ^wire, _}
  end

  for {hook, outcome} <- [before_send: :not_sent, after_authorize: :outcome_unknown] do
    @tag hook: hook, outcome: outcome
    test "classifies a slow transport at #{hook}", %{hook: hook, outcome: outcome} do
      {client, conn, wire} = connected()
      peer = self()
      :sys.replace_state(conn, &put_in(&1.socket[hook], {peer, hook}))

      task =
        Task.async(fn ->
          RexEx.call(client, "session.destroy", %{"session_id" => "s"}, timeout: 100)
        end)

      assert_receive {^hook, ^conn}, 500
      assert {:error, %Error{kind: :timeout, outcome: ^outcome}} = Task.await(task)
      send(conn, {:release, hook})

      if outcome == :not_sent do
        assert {:ok, %{pending: 0}} = RexEx.stats(client)
        refute_receive {:request, ^wire, _}
      else
        assert_receive {:request, ^wire, %{"method" => "session.destroy"}}
      end
    end
  end

  test "an unencodable payload fails only its own call" do
    {client, conn, wire} = connected()
    bystander = Task.async(fn -> RexEx.call(client, "session.list") end)
    assert_receive {:request, ^wire, %{"id" => id, "method" => "session.list"}}

    for payload <- [%{"data" => <<255>>}, %{"data" => [1 | 2]}, %{<<255>> => 1}] do
      assert {:error, %Error{kind: :invalid_payload, outcome: :not_sent}} =
               RexEx.call(client, "example.call", payload)
    end

    send(conn, {:receive, wire, [response(id, %{"sessions" => []})]})
    assert {:ok, %{"sessions" => []}} = Task.await(bystander)
    assert %{phase: :ready, epoch: 1} = RexEx.connection_status(client)
    refute_receive {:request, ^wire, _}
  end

  test "one deadline covers attachment and the requested mutation" do
    {client, conn, wire} = connected(timeout: 100)
    task = Task.async(fn -> RexEx.Sessions.destroy(client, "s") end)
    assert_receive {:request, ^wire, %{"id" => aid, "method" => "session.attach"}}
    assert {:error, %Error{kind: :timeout, outcome: :not_sent}} = Task.await(task)
    send(conn, {:receive, wire, [response(aid, %{"client_id" => "c", "view" => %{}})]})
    refute_receive {:request, ^wire, %{"method" => "session.destroy"}}
  end

  for ending <- [:timeout, :caller_down] do
    @tag ending: ending
    test "an ambiguous detach (#{ending}) requires a fresh attachment", %{ending: ending} do
      {client, conn, wire} = connected()
      attached = %{"client_id" => "c", "view" => %{"session_id" => "s", "revision" => 1}}

      attach = Task.async(fn -> RexEx.Sessions.attach(client, "s") end)
      assert_receive {:request, ^wire, %{"id" => id, "method" => "session.attach"}}
      send(conn, {:receive, wire, [response(id, attached)]})
      assert {:ok, _attachment} = Task.await(attach)

      timeout = if ending == :timeout, do: 100, else: 5_000

      {caller, monitor} =
        spawn_monitor(fn ->
          RexEx.call(client, "session.detach", %{"session_id" => "s"}, timeout: timeout)
        end)

      assert_receive {:request, ^wire, %{"id" => id, "method" => "session.detach"}}
      if ending == :caller_down, do: Process.exit(caller, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^caller, _reason}, 1_000
      eventually(fn -> assert :sys.get_state(conn).pending == %{} end)

      # Rex completes the detach after the client stopped waiting for it.
      send(conn, {:receive, wire, [response(id, %{})]})

      view = Task.async(fn -> RexEx.Sessions.view(client, "s") end)
      assert_receive {:request, ^wire, %{"id" => id, "method" => "session.attach"}}
      send(conn, {:receive, wire, [response(id, attached)]})
      assert_receive {:request, ^wire, %{"id" => id, "method" => "session.view"}}
      send(conn, {:receive, wire, [response(id, %{"session_id" => "s", "revision" => 2})]})
      assert {:ok, %{"revision" => 2}} = Task.await(view)
    end
  end

  test "server readiness shares one deadline with the version request" do
    {client, _conn, wire} = connected(timeout: 2_000)
    started = System.monotonic_time(:millisecond)

    assert {:error, %Error{kind: :timeout, outcome: :outcome_unknown}} =
             RexEx.Server.readiness(client, timeout: 100)

    assert System.monotonic_time(:millisecond) - started < 1_000
    assert_receive {:request, ^wire, %{"method" => "server.version"}}

    assert {:error, %Error{kind: :invalid_options}} =
             RexEx.Server.readiness(client, timeot: 100)
  end

  test "perform waits locally for the requested action timeout" do
    {client, conn, wire} = connected(timeout: 100)
    before = RexEx.Request.now()
    task = Task.async(fn -> RexEx.Clients.perform(client, "c2", "act", timeout_ms: 5_000) end)

    assert_receive {:request, ^wire,
                    %{
                      "id" => id,
                      "method" => "client.perform",
                      "payload" => %{
                        "client_id" => "c2",
                        "action" => "act",
                        "timeout_ms" => 5_000
                      }
                    }}

    assert %{^id => %{deadline: deadline}} = :sys.get_state(conn).pending
    assert deadline > before + 5_000
    send(conn, {:receive, wire, [response(id, %{"result" => 1})]})
    assert {:ok, %{"result" => 1}} = Task.await(task)

    # A shorter action timeout keeps the client's own RPC budget.
    before = RexEx.Request.now()
    task = Task.async(fn -> RexEx.Clients.perform(client, "c2", "act", timeout_ms: 0) end)
    assert_receive {:request, ^wire, %{"id" => id, "method" => "client.perform"}}
    assert %{^id => %{deadline: deadline}} = :sys.get_state(conn).pending
    assert deadline < before + 1_000
    send(conn, {:receive, wire, [response(id, %{})]})
    assert {:ok, %{}} = Task.await(task)

    assert {:error, %Error{kind: :invalid_options}} =
             RexEx.Clients.perform(client, "c2", "act", timeout_ms: 4_294_967_295)
  end

  test "a shared attachment keeps each caller's own deadline" do
    {client, conn, wire} = connected()

    short =
      Task.async(fn ->
        deadline = RexEx.Request.now() + 150
        RexEx.connection_call(client, {:attach, "s", :meta, nil}, deadline)
      end)

    assert_receive {:request, ^wire, %{"id" => aid, "method" => "session.attach"}}

    long = Task.async(fn -> RexEx.Sessions.attach(client, "s") end)
    eventually(fn -> assert map_size(:sys.get_state(conn).pending[aid].callers) == 2 end)
    assert {:error, %Error{kind: :timeout, outcome: :outcome_unknown}} = Task.await(short)

    send(
      conn,
      {:receive, wire,
       [response(aid, %{"client_id" => "c", "view" => %{"session_id" => "s", "revision" => 1}})]}
    )

    assert {:ok, %{client_id: "c"}} = Task.await(long)
    refute_receive {:request, ^wire, %{"method" => "session.attach"}}
  end

  for phase <- [:ready, :handshaking] do
    @tag phase: phase
    test "bounds mailbox growth with 2,000 callers while #{phase}", %{phase: phase} do
      client = start_client(max_queued: 16, max_pending: 4)
      assert_receive {:dial, worker}
      [{conn, _admission}] = Registry.lookup(RexEx.ConnectionRegistry, client)

      if phase == :ready do
        send(worker, {:open, :ok})
        assert :ok = RexEx.await_ready(client)
        assert_receive {:activated, ^conn, _wire}
      else
        assert %{phase: :handshaking} = RexEx.connection_status(client)
      end

      parent = self()
      gate = make_ref()
      assert :ok = :sys.suspend(conn)

      try do
        callers =
          for _ <- 1..2_000 do
            spawn(fn ->
              receive do
                ^gate ->
                  send(parent, {gate, RexEx.call(client, "session.destroy", %{}, timeout: 300)})
              end
            end)
          end

        Enum.each(callers, &send(&1, gate))

        results =
          Enum.frequencies(
            for _ <- callers do
              assert_receive {^gate, {:error, %Error{kind: kind, outcome: :not_sent}}}, 2_000
              kind
            end
          )

        assert results == %{busy: 1_984, timeout: 16}
        {:messages, messages} = Process.info(conn, :messages)
        assert Enum.count(messages, &match?({:"$gen_call", _, _}, &1)) == 16
      after
        :sys.resume(conn)
      end

      eventually(fn -> assert {:ok, %{queued_calls: 0, pending: 0}} = RexEx.stats(client) end)
      refute_receive {:request, _, _}
    end
  end

  defp eventually(assertion, retries \\ 100)

  defp eventually(assertion, 0), do: assertion.()

  defp eventually(assertion, retries) do
    assertion.()
  rescue
    ExUnit.AssertionError ->
      Process.sleep(1)
      eventually(assertion, retries - 1)
  end

  test "uses the supervised API over a real local WebSocket" do
    {path, peer} =
      ControlServer.start(fn socket ->
        assert :ok = ControlServer.upgrade(socket)
        ControlServer.assert_hello(socket)

        assert :ok =
                 ControlServer.send_json(socket, %{
                   "type" => "welcome",
                   "protocol" => "rex.control.v1",
                   "api_revision" => 31,
                   "limits" => %{"max_message_bytes" => 1_048_576}
                 })

        ControlServer.assert_version_request(socket)

        assert :ok =
                 ControlServer.send_json(
                   socket,
                   response("1", %{
                     "rex_version" => "fixture",
                     "platform" => "fixture",
                     "dirty" => false
                   })
                 )

        assert {8, <<1000::16>>} = ControlServer.read_frame(socket)
      end)

    client = start_supervised!({RexEx, socket: path, api_revision: 31}, restart: :temporary)
    assert :ok = RexEx.await_ready(client)
    assert {:ok, %{"rex_version" => "fixture"}} = RexEx.Server.version(client)
    assert :ok = RexEx.stop(client)
    Task.await(peer)
  end

  defp response(id, payload),
    do: %{"type" => "response", "id" => id, "seq" => 0, "payload" => payload}

  defp start_client(opts \\ []) do
    start_supervised!(
      {RexEx,
       Keyword.merge(
         [
           socket: FakeTransport.path(),
           transport: FakeTransport,
           reconnect_min: 5,
           reconnect_max: 20
         ],
         opts
       )}
    )
  end

  defp connected(opts \\ []) do
    client = start_client(opts)
    assert_receive {:dial, worker}
    send(worker, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, ref}
    {client, conn, ref}
  end
end
