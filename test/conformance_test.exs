defmodule RexEx.ConformanceTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Event, Events, Exec, Layout, Server, Target, Terminals, Workspace}
  alias RexEx.Test.ConformanceServer

  for revision <- [30, 31] do
    test "negotiates revision #{revision}, correlates out-of-order RPCs, and preserves UTF-8" do
      parent = self()

      handler = fn
        "server.version", _payload, state ->
          {:reply,
           %{
             "rex_version" => "1.0.1-conformance",
             "platform" => "linux",
             "dirty" => false,
             "api_revision" => unquote(revision)
           }, state}

        "echo.first", _payload, state ->
          send(parent, :first_received)
          {:defer, :first, state}

        "echo.second", payload, state ->
          {:reply, %{"echo" => payload["text"]}, state}

        "server.fail", _payload, state ->
          {:error, "bad_request", 400, "invalid param", state}
      end

      {socket, server} = ConformanceServer.start(revision: unquote(revision), handler: handler)

      client =
        start_supervised!({RexEx, socket: socket, api_revision: unquote(revision)})

      assert :ok = RexEx.await_ready(client)

      assert {:ok, %{"rex_version" => "1.0.1-conformance", "api_revision" => unquote(revision)}} =
               Server.version(client)

      # Out-of-order concurrent RPC correlation over real WebSocket
      first_task = Task.async(fn -> RexEx.call(client, "echo.first", %{"n" => 1}) end)
      assert_receive :first_received
      utf8 = "héllo-λ-日本語-🚀"
      assert {:ok, %{"echo" => ^utf8}} = RexEx.call(client, "echo.second", %{"text" => utf8})

      ConformanceServer.push_reply(server, :first, %{"done" => true})
      assert {:ok, %{"done" => true}} = Task.await(first_task)

      # Server error outcome is :server_replied
      assert {:error,
              %Error{
                kind: :server,
                outcome: :server_replied,
                reason: %{"code" => "bad_request", "status" => 400}
              }} = RexEx.call(client, "server.fail", %{})
    end

    test "runs Workspace, Exec, and Events.stream with explicit gap over real WebSocket on revision #{revision}" do
      parent = self()

      handler = fn
        "session.create", payload, state ->
          {:reply,
           %{
             "session_id" => "s-conf",
             "label" => payload["label"],
             "initial_windows" => [
               %{"window_id" => "w-conf", "block_ids" => ["b-conf"], "revision" => 1}
             ]
           }, state}

        "session.attach", %{"session_id" => sid}, state ->
          {:reply, %{"client_id" => "c-conf", "view" => %{"session_id" => sid, "revision" => 1}},
           state}

        "com.superlogical.terminal.process", _payload, state ->
          {:reply, %{"last_exit" => %{"exit_code" => 0}}, state}

        "com.superlogical.terminal.format", _payload, state ->
          {:reply, %{"content" => "conformance-ok"}, state}

        "session.destroy", %{"session_id" => sid}, state ->
          send(parent, {:destroyed, sid})
          {:reply, %{}, state}
      end

      {socket, server} = ConformanceServer.start(revision: unquote(revision), handler: handler)
      client = start_supervised!({RexEx, socket: socket, api_revision: unquote(revision)})
      assert :ok = RexEx.await_ready(client)

      # Direct Exec.run/3 over real WebSocket
      assert {:ok, %Exec.Result{exit_code: 0, output: "conformance-ok", truncated: false}} =
               Exec.run(client, ["/bin/echo", "conformance-ok"], timeout: 2_000)

      assert_receive {:destroyed, "s-conf"}

      # Workspace.with_session + Events.stream explicit gap
      assert :ok =
               Workspace.with_session(
                 client,
                 [label: "conf-ws", layout: Layout.terminal()],
                 fn ws ->
                   assert {:ok, %Target{session_id: "s-conf", block_id: "b-conf"}} =
                            Workspace.primary_target(ws)

                   stream_task =
                     Task.async(fn ->
                       Events.stream(client, session_id: ws.session_id, idle_timeout: 2_000)
                       |> Stream.each(fn
                         {:snapshot, _} -> send(parent, :stream_ready)
                         _other -> :ok
                       end)
                       |> Enum.to_list()
                     end)

                   assert_receive :stream_ready

                   ConformanceServer.push_event(server, %{
                     "type" => "session_event",
                     "payload" => %{
                       "session_id" => ws.session_id,
                       "event" => %{
                         "type" => "session_label_changed",
                         "payload" => %{"label" => "new"}
                       }
                     }
                   })

                   # Inject an explicit wire sequence gap (skip seq 2 -> send seq 5)
                   ConformanceServer.push_event(
                     server,
                     %{
                       "type" => "session_event",
                       "payload" => %{
                         "session_id" => ws.session_id,
                         "event" => %{
                           "type" => "session_label_changed",
                           "payload" => %{"label" => "skipped"}
                         }
                       }
                     },
                     5
                   )

                   assert [
                            {:snapshot, %{client_id: "c-conf"}},
                            {:event, %Event{seq: 1, session_event: "session_label_changed"}},
                            {:gap, %Error{kind: :event_loss, reason: {:sequence_gap, 2, 5}}}
                          ] = Task.await(stream_task)

                   :ok
                 end
               )

      assert_receive {:destroyed, "s-conf"}
    end
  end

  test "enforces scoped target epoch invalidation across reconnect over real WebSocket" do
    handler = fn
      "session.create", _payload, state ->
        {:reply,
         %{
           "session_id" => "s1",
           "initial_windows" => [%{"window_id" => "w1", "block_ids" => ["b1"], "revision" => 1}]
         }, state}

      "session.attach", %{"session_id" => sid}, state ->
        {:reply, %{"client_id" => "c1", "view" => %{"session_id" => sid, "revision" => 1}}, state}
    end

    {socket, server} = ConformanceServer.start(revision: 31, accepts: 2, handler: handler)
    client = start_supervised!({RexEx, socket: socket, reconnect_min: 20, reconnect_max: 50})
    assert :ok = RexEx.await_ready(client)

    assert {:ok, %Workspace{active_target: stale_target}} = Workspace.open(client)
    assert %{epoch: 1} = RexEx.connection_status(client)

    ConformanceServer.drop_connection(server)
    wait_for_epoch(client, 2)

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} =
             Terminals.read(client, stale_target)
  end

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
