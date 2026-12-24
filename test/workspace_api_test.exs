defmodule RexEx.WorkspaceApiTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Layout, Target, Window, Workspace}
  alias RexEx.Test.{ConformanceServer, FakeTransport}

  test "open, split, new_window, focus, and close compose cleanly for owned workspace" do
    {client, conn, wire} = client()

    task =
      Task.async(fn ->
        assert {:ok, %Workspace{session_id: "s1", ownership: :owned, active_target: t1} = ws} =
                 Workspace.open(client, label: "demo")

        assert %Target{session_id: "s1", block_id: "b1", scope: {^client, _}} = t1
        assert {:ok, ^t1} = Workspace.primary_target(ws)
        assert [t1] == Workspace.targets(ws)

        assert {:ok, ws, [t2]} = Workspace.split(ws, :horizontal, Layout.terminal())
        assert ws.active_target == t2
        assert [^t1, ^t2] = Workspace.targets(ws)

        assert {:ok, ws, %Window{id: "w2", blocks: [t3]}} =
                 Workspace.new_window(ws, Layout.terminal())

        assert ws.active_target == t3
        assert [^t1, ^t2, ^t3] = Workspace.targets(ws)

        assert {:ok, ws} = Workspace.focus(ws, t1)
        assert ws.active_target == t1

        assert :ok = Workspace.close(ws)
        :ok
      end)

    assert_receive {:request, ^wire, %{"method" => "session.create", "id" => id1}}

    deliver(conn, wire, [
      response(
        id1,
        %{
          "session_id" => "s1",
          "initial_windows" => [%{"window_id" => "w1", "block_ids" => ["b1"], "revision" => 1}]
        },
        1
      )
    ])

    attach(conn, wire, "s1")

    assert_receive {:request, ^wire, %{"method" => "session.new_split", "id" => id2}}
    deliver(conn, wire, [response(id2, %{"block_ids" => ["b2"], "revision" => 2}, 2)])

    assert_receive {:request, ^wire, %{"method" => "session.new_window", "id" => id3}}

    deliver(conn, wire, [
      response(id3, %{"window_id" => "w2", "block_ids" => ["b3"], "revision" => 3}, 3)
    ])

    assert_receive {:request, ^wire, %{"method" => "session.focus_block", "id" => id4}}
    deliver(conn, wire, [response(id4, %{"revision" => 4}, 4)])

    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id5}}
    deliver(conn, wire, [response(id5, %{}, 5)])

    assert :ok = Task.await(task)
  end

  test "attach/2 creates a borrowed workspace populated from view, close/2 does not destroy, destroy/2 does" do
    {client, conn, wire} = client()

    task =
      Task.async(fn ->
        assert {:ok, %Workspace{ownership: :borrowed, windows: [win], active_target: active} = ws,
                %{client_id: "c1"}} = Workspace.attach(client, "s-user")

        assert win.id == "w1"

        assert [
                 %Target{block_id: "b1", scope: {^client, _}},
                 %Target{block_id: "b2", scope: {^client, _}}
               ] =
                 win.blocks

        assert %Target{session_id: "s-user", block_id: "b2", scope: {^client, _}} = active

        # Closing a borrowed workspace MUST NOT destroy the user session
        assert :ok = Workspace.close(ws)

        # Explicit destroy/2 destroys it when requested
        assert :ok = Workspace.destroy(ws)
        :ok
      end)

    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => id1}}

    deliver(conn, wire, [
      response(
        id1,
        %{
          "client_id" => "c1",
          "view" => %{
            "session_id" => "s-user",
            "revision" => 3,
            "active_window_id" => "w1",
            "windows" => [
              %{
                "window_id" => "w1",
                "focused_block_id" => "b2",
                "layout" => %{
                  "split" => %{
                    "before" => %{"block" => %{"block_id" => "b1"}},
                    "after" => %{"block" => %{"block_id" => "b2"}}
                  }
                }
              }
            ]
          }
        },
        1
      )
    ])

    # Only ONE session.destroy should arrive (from explicit destroy/2, NOT from close/2)
    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id2}}
    deliver(conn, wire, [response(id2, %{}, 2)])

    assert :ok = Task.await(task)
  end

  test "with_session reports cleanup_failed while preserving result, and cleans up on exception" do
    {client, conn, wire} = client()

    # 1. Cleanup failure after normal return preserves result
    task =
      Task.async(fn ->
        Workspace.with_session(client, [label: "cleanup-fail"], fn %Workspace{session_id: "s1"} ->
          {:computed, 42}
        end)
      end)

    assert_receive {:request, ^wire, %{"method" => "session.create", "id" => id1}}

    deliver(conn, wire, [
      response(
        id1,
        %{
          "session_id" => "s1",
          "initial_windows" => [%{"window_id" => "w1", "block_ids" => ["b1"], "revision" => 1}]
        },
        1
      )
    ])

    attach(conn, wire, "s1")
    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id2}}

    deliver(conn, wire, [
      %{
        "type" => "response",
        "id" => id2,
        "seq" => 2,
        "error" => %{"code" => "busy", "status" => 503, "message" => "locked"}
      }
    ])

    assert {:error,
            %Error{
              kind: :cleanup_failed,
              reason: %{result: {:computed, 42}, cleanup_error: %Error{kind: :server}}
            }} = Task.await(task)

    # 2. Exception still attempts cleanup and propagates
    task2 =
      Task.async(fn ->
        try do
          Workspace.with_session(client, [label: "boom"], fn %Workspace{session_id: "s2"} ->
            raise "caller failure"
          end)
        rescue
          e in RuntimeError -> {:rescued, e.message}
        end
      end)

    assert_receive {:request, ^wire, %{"method" => "session.create", "id" => id3}}

    deliver(conn, wire, [
      response(
        id3,
        %{
          "session_id" => "s2",
          "initial_windows" => [%{"window_id" => "w1", "block_ids" => ["b1"], "revision" => 1}]
        },
        3
      )
    ])

    attach(conn, wire, "s2")
    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id4}}
    deliver(conn, wire, [response(id4, %{}, 4)])

    assert {:rescued, "caller failure"} = Task.await(task2)
  end

  test "open/2 reconciles verified owned session on malformed initial_windows, preserves cleanup failure, and skips destroy when idempotent" do
    {client, conn, wire} = client()

    # 1. Non-idempotent open with malformed initial_windows destroys session and returns original error
    t1 = Task.async(fn -> Workspace.open(client, label: "bad-1") end)
    assert_receive {:request, ^wire, %{"method" => "session.create", "id" => id1}}

    deliver(conn, wire, [
      response(id1, %{"session_id" => "s-bad-1", "initial_windows" => [%{"bad" => true}]}, 1)
    ])

    attach(conn, wire, "s-bad-1")
    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id2}}
    deliver(conn, wire, [response(id2, %{}, 2)])

    assert {:error,
            %Error{
              kind: :invalid_response,
              reason: {:invalid_initial_windows, "s-bad-1"},
              outcome: :server_replied
            }} = Task.await(t1)

    # 2. Non-idempotent open when cleanup also fails preserves both errors
    t2 = Task.async(fn -> Workspace.open(client, label: "bad-2") end)
    assert_receive {:request, ^wire, %{"method" => "session.create", "id" => id3}}

    deliver(conn, wire, [
      response(id3, %{"session_id" => "s-bad-2", "initial_windows" => [%{"bad" => true}]}, 3)
    ])

    attach(conn, wire, "s-bad-2")
    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id4}}

    deliver(conn, wire, [
      %{
        "type" => "response",
        "id" => id4,
        "seq" => 4,
        "error" => %{"code" => "busy", "status" => 503, "message" => "locked"}
      }
    ])

    assert {:error,
            %Error{
              kind: :cleanup_failed,
              reason: %{
                operation_error: %Error{
                  kind: :invalid_response,
                  reason: {:invalid_initial_windows, "s-bad-2"}
                },
                cleanup_error: %Error{kind: :server}
              }
            }} = Task.await(t2)

    # 3. Idempotent open does NOT destroy the returned session automatically
    t3 = Task.async(fn -> Workspace.open(client, label: "idem", idempotency_key: "key-1") end)
    assert_receive {:request, ^wire, %{"method" => "session.create", "id" => id5}}

    deliver(conn, wire, [
      response(id5, %{"session_id" => "s-idem", "initial_windows" => [%{"bad" => true}]}, 5)
    ])

    assert {:error,
            %Error{
              kind: :invalid_response,
              reason: {:invalid_initial_windows, "s-idem"},
              outcome: :server_replied
            }} = Task.await(t3)

    refute_receive {:request, ^wire, %{"method" => "session.destroy"}}, 50

    # 4. with_session/3 applies the caller's cleanup budget when open itself fails
    before = RexEx.Request.now()

    t4 =
      Task.async(fn ->
        Workspace.with_session(client, [label: "bad-4", cleanup_timeout: 10_000], fn _ws ->
          flunk("callback must not run when open fails")
        end)
      end)

    assert_receive {:request, ^wire, %{"method" => "session.create", "id" => id6}}

    deliver(conn, wire, [
      response(id6, %{"session_id" => "s-bad-4", "initial_windows" => [%{"bad" => true}]}, 6)
    ])

    attach(conn, wire, "s-bad-4")
    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id7}}

    assert %{^id7 => %{deadline: deadline}} = :sys.get_state(conn).pending
    assert deadline >= before + 10_000
    assert deadline <= RexEx.Request.now() + 10_000

    deliver(conn, wire, [response(id7, %{}, 7)])

    assert {:error,
            %Error{
              kind: :invalid_response,
              reason: {:invalid_initial_windows, "s-bad-4"},
              outcome: :server_replied
            }} = Task.await(t4)
  end

  test "stale workspace handle after reconnect fails locally across all operations" do
    handler = fn
      "session.create", _payload, state ->
        {:reply,
         %{
           "session_id" => "s1",
           "initial_windows" => [%{"window_id" => "w1", "block_ids" => ["b1"], "revision" => 1}]
         }, state}
    end

    {socket, server} = ConformanceServer.start(revision: 31, accepts: 2, handler: handler)
    client = start_supervised!({RexEx, socket: socket, reconnect_min: 20, reconnect_max: 50})
    assert :ok = RexEx.await_ready(client)

    assert {:ok, ws} = Workspace.open(client)
    {:ok, stale_target} = Workspace.primary_target(ws)
    ConformanceServer.drop_connection(server)
    wait_for_epoch(client, 2)

    assert {:ok, fresh_target} = Target.bind(client, "s1", "b1")

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} = Workspace.close(ws)
    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} = Workspace.destroy(ws)
    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} = Workspace.view(ws)

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} =
             Workspace.set_label(ws, "renamed")

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} =
             Workspace.new_window(ws, Layout.terminal())

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} =
             Workspace.split(ws, :horizontal, Layout.terminal())

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} =
             Workspace.split(ws, :horizontal, Layout.terminal(), anchor: fresh_target)

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} =
             Workspace.focus(ws, stale_target)

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} =
             Workspace.focus(ws, fresh_target)

    assert [{:error, %Error{kind: :connection_changed, outcome: :not_sent}}] =
             Workspace.events(ws, idle_timeout: 500) |> Enum.to_list()

    assert {:ok, %{subscriptions: 0}} = RexEx.stats(client)
  end

  test "rejects foreign focus target and invalid options" do
    ws = %Workspace{client: self(), session_id: "s1", ownership: :owned}
    assert {:error, %Error{kind: :invalid_target}} = Workspace.primary_target(ws)

    assert {:error, %Error{kind: :invalid_target}} =
             Workspace.focus(ws, %Target{session_id: "other", block_id: "b1"})

    assert {:error, %Error{kind: :invalid_options}} = Workspace.open(self(), :not_a_list)
  end

  defp client do
    client =
      start_supervised!(
        {RexEx, socket: FakeTransport.path(), transport: FakeTransport},
        id: make_ref()
      )

    assert_receive {:dial, worker}
    send(worker, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end

  defp attach(conn, wire, sid) do
    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => id}}

    deliver(conn, wire, [
      response(id, %{"client_id" => "c1", "view" => %{"session_id" => sid, "revision" => 1}}, 0)
    ])
  end

  defp deliver(conn, wire, messages), do: send(conn, {:receive, wire, messages})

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
