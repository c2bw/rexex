defmodule RexEx.R5ResilienceTest do
  use ExUnit.Case, async: true

  alias RexEx.{Endpoint, Error, Event, Events, ProgramStatus, Protocol, Secret, Server}
  alias RexEx.Test.{ConformanceServer, FakeTransport}

  describe "deterministic property and malformed-input fuzzing" do
    test "protocol, event, and program status decoders never crash or allocate dynamic atoms" do
      rng = :rand.seed_s(:exsss, {101, 202, 303})

      # Warm up expected atoms once before measuring atom count
      _ = Protocol.incoming(%{})
      _ = Protocol.welcome(%{}, {30, 31})
      _ = Protocol.data_welcome(<<>>)
      _ = Event.from_envelope(%{})
      _ = ProgramStatus.from_map(%{})

      {_, _} =
        Enum.reduce(1..200, {rng, :ok}, fn i, {state, :ok} ->
          {val, state} = random_term(state, 3)

          _ = Protocol.incoming(val)
          _ = Protocol.welcome(val, {30, 31})
          _ = Protocol.data_welcome(val)
          _ = Event.from_envelope(val)
          _ = ProgramStatus.from_map(val)

          # Also test arbitrary unknown string event/state/kind values
          key = "dyn_unknown_field_#{i}"

          ev = %{
            "type" => "event",
            "seq" => i,
            "payload" => %{"type" => key, "payload" => %{key => i}}
          }

          assert {:ok, %Event{type: ^key}} = Event.from_envelope(ev)

          ps = %{"state" => key, "kind" => key, "updated_at" => "2026-12-10T00:00:00Z"}
          assert {:ok, %ProgramStatus{state: :idle, kind: nil}} = ProgramStatus.from_map(ps)

          {state, :ok}
        end)

      for i <- [1, 50, 100, 200] do
        assert_raise ArgumentError, fn -> String.to_existing_atom("dyn_unknown_field_#{i}") end
      end
    end

    test "request encoder round-trips valid JSON maps and rejects non-encodable terms" do
      for text <- ["", "ascii", "utf8-λ-🚀", String.duplicate("a", 4_096)] do
        assert {:ok, encoded} = Protocol.request("req-1", "test.echo", %{"text" => text})

        assert %{
                 "type" => "request",
                 "id" => "req-1",
                 "method" => "test.echo",
                 "payload" => %{"text" => ^text}
               } =
                 JSON.decode!(encoded)
      end

      assert {:error, :invalid_json} = Protocol.request("1", "m", %{"pid" => self()})
      assert {:error, :invalid_json} = Protocol.request("1", "m", %{"tuple" => {:a, :b}})
    end
  end

  describe "overload, memory bounds, and cleanup" do
    test "enforces max_pending bound with :busy (:not_sent) and cleans up to zero" do
      client =
        start_supervised!(
          {RexEx,
           socket: FakeTransport.path(), transport: FakeTransport, max_pending: 2, max_queued: 4}
        )

      assert_receive {:dial, worker}
      send(worker, {:open, :ok})
      assert :ok = RexEx.await_ready(client)
      assert_receive {:activated, conn, wire}

      t1 = Task.async(fn -> RexEx.call(client, "slow.one", %{}) end)
      t2 = Task.async(fn -> RexEx.call(client, "slow.two", %{}) end)

      assert_receive {:request, ^wire, %{"method" => "slow.one", "id" => id1}}, 1_000
      assert_receive {:request, ^wire, %{"method" => "slow.two", "id" => id2}}, 1_000

      assert {:error, %Error{kind: :busy, outcome: :not_sent}} =
               RexEx.call(client, "slow.three", %{})

      assert {:ok, %{pending: 2}} = RexEx.stats(client)

      send(conn, {:receive, wire, [response(id1, %{"n" => 1}, 1), response(id2, %{"n" => 2}, 2)]})
      assert {:ok, %{"n" => 1}} = Task.await(t1)
      assert {:ok, %{"n" => 2}} = Task.await(t2)
      assert {:ok, %{pending: 0, subscriptions: 0}} = RexEx.stats(client)
    end

    test "enforces subscription byte budget and drops overflowing subscriber cleanly" do
      client = start_supervised!({RexEx, socket: FakeTransport.path(), transport: FakeTransport})
      assert_receive {:dial, worker}
      send(worker, {:open, :ok})
      assert :ok = RexEx.await_ready(client)
      assert_receive {:activated, conn, wire}

      assert {:ok, ref} = Events.subscribe(client, credit: 1, buffer: 64)
      huge = String.duplicate("x", 600_000)

      for seq <- 1..5 do
        send(
          conn,
          {:receive, wire,
           [
             %{
               "type" => "event",
               "seq" => seq,
               "payload" => %{"type" => "big", "payload" => %{"blob" => huge}}
             }
           ]}
        )
      end

      assert_receive {:rex_ex, ^ref, {:event, %{"seq" => 1}}}, 1_000

      assert_receive {:rex_ex, ^ref, {:error, %Error{kind: :event_loss, reason: :overflow}}},
                     1_000

      assert {:ok, %{subscriptions: 0}} = RexEx.stats(client)
    end
  end

  describe "redaction" do
    test "redacts secret tokens and endpoint paths/host IDs on inspect and status" do
      token = "top-secret-reconnect-token-98765"
      wrapped = Secret.wrap(token)
      refute String.contains?(inspect(wrapped), token)
      assert Secret.reveal(wrapped) == token

      {:ok, unix_ep} = Endpoint.unix("/private/secret/path/rex.sock")
      refute String.contains?(inspect(unix_ep), "/private/secret/path/rex.sock")

      {:ok, bridge_ep} = Endpoint.bridge("/private/bridge.sock", "secret-host-id-12345")
      inspected_bridge = inspect(bridge_ep)
      refute String.contains?(inspected_bridge, "/private/bridge.sock")
      refute String.contains?(inspected_bridge, "secret-host-id-12345")
    end
  end

  describe "server restart and no-replay over real WebSocket" do
    test "reports :outcome_unknown on abrupt server restart, never replays, and recovers on new epoch" do
      parent = self()

      handler = fn
        "mutate.once", _payload, state ->
          count = Map.get(state, :calls, 0) + 1
          send(parent, {:mutate_called, count})
          {:defer, :hold, Map.put(state, :calls, count)}

        "server.version", _payload, state ->
          {:reply, %{"rex_version" => "1.0.1-restarted", "platform" => "linux", "dirty" => false},
           state}
      end

      {socket, server} = ConformanceServer.start(revision: 31, accepts: 2, handler: handler)
      client = start_supervised!({RexEx, socket: socket, reconnect_min: 20, reconnect_max: 50})
      assert :ok = RexEx.await_ready(client)

      task = Task.async(fn -> RexEx.call(client, "mutate.once", %{"x" => 1}) end)
      assert_receive {:mutate_called, 1}, 1_000

      # Simulate abrupt server restart while mutation is in flight
      ConformanceServer.drop_connection(server)

      assert {:error, %Error{kind: :disconnected, outcome: :outcome_unknown}} = Task.await(task)

      # Wait for client to reconnect at epoch 2
      wait_for_epoch(client, 2)
      refute_received {:mutate_called, 2}

      # New calls succeed cleanly after restart
      assert {:ok, %{"rex_version" => "1.0.1-restarted"}} = Server.version(client)
      assert {:ok, %{pending: 0}} = RexEx.stats(client)
      assert :ok = RexEx.stop(client)
    end
  end

  describe "revision 30 and 31 generated catalog parity" do
    test "both revisions expose identical 51 reviewed bindings and valid manifests" do
      m30 = File.read!("schema_snapshots/30/manifest.json") |> JSON.decode!()
      m31 = File.read!("schema_snapshots/31/manifest.json") |> JSON.decode!()

      gen30 =
        m30["methods"]
        |> Enum.filter(fn {_k, v} -> v["generate"] == true end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      gen31 =
        m31["methods"]
        |> Enum.filter(fn {_k, v} -> v["generate"] == true end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      assert length(gen30) == 51
      assert gen30 == gen31

      for method <- gen30 do
        assert {:ok, _} = RexEx.Generated.Revision30.binding(method)
        assert {:ok, _} = RexEx.Generated.Revision31.binding(method)
      end
    end
  end

  defp random_term(rng, 0) do
    {choice, rng} = :rand.uniform_s(6, rng)

    val =
      case choice do
        1 -> nil
        2 -> true
        3 -> :rand.uniform(1000) - 500
        4 -> <<0xFF, 0xFE>>
        5 -> "str-#{choice}"
        6 -> []
      end

    {val, rng}
  end

  defp random_term(rng, depth) do
    {choice, rng} = :rand.uniform_s(5, rng)

    case choice do
      1 ->
        {k, rng} = random_term(rng, 0)
        {v, rng} = random_term(rng, depth - 1)
        {%{to_string_safe(k) => v}, rng}

      2 ->
        {a, rng} = random_term(rng, depth - 1)
        {[a], rng}

      3 ->
        {<<0x81, 0::248>>, rng}

      4 ->
        {<<0x82, 1>>, rng}

      5 ->
        random_term(rng, 0)
    end
  end

  defp to_string_safe(v) when is_binary(v), do: v
  defp to_string_safe(v), do: inspect(v)

  defp response(id, payload, seq),
    do: %{"type" => "response", "id" => id, "seq" => seq, "payload" => payload}

  defp wait_for_epoch(client, target_epoch) do
    case RexEx.connection_status(client) do
      %{phase: :ready, epoch: epoch} when epoch >= target_epoch ->
        :ok

      _other ->
        Process.sleep(15)
        wait_for_epoch(client, target_epoch)
    end
  end
end
