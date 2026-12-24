defmodule RexEx.ExecTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Exec, Target}
  alias RexEx.Test.{ConformanceServer, FakeTransport}

  test "run/3 executes directly with shell: none, captures bounded output, and reports cleanup: :ok" do
    {client, conn, wire} = client()

    task =
      Task.async(fn ->
        Exec.run(client, ["/bin/sh", "-c", "printf ok"],
          cwd: "/tmp",
          env: %{"A" => "1"},
          max_bytes: 1024,
          timeout: 1_000
        )
      end)

    assert_receive {:request, ^wire,
                    %{
                      "method" => "session.create",
                      "id" => id1,
                      "payload" => %{"initial_windows" => [%{"layout" => layout}]}
                    }}

    assert layout["block"]["options"]["shell"] == "none"
    assert layout["block"]["options"]["command"] == ["/bin/sh", "-c", "printf ok"]
    assert layout["block"]["options"]["cwd"] == "/tmp"
    assert layout["block"]["options"]["env"] == %{"A" => "1"}
    assert layout["block"]["options"]["exit"] == %{"on_completion" => false}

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

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.process", "id" => id2}}

    deliver(conn, wire, [
      response(id2, %{"last_exit" => %{"exit_code" => 7, "error" => "exit status 7"}}, 2)
    ])

    assert_receive {:request, ^wire,
                    %{
                      "method" => "com.superlogical.terminal.format",
                      "id" => id3,
                      "payload" => %{"args" => %{"max_bytes" => 1024, "trim" => true}}
                    }}

    deliver(conn, wire, [response(id3, %{"content" => "partial", "id" => 99}, 3)])

    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id4}}
    deliver(conn, wire, [response(id4, %{}, 4)])

    assert {:ok,
            %Exec.Result{
              exit_code: 7,
              error: "exit status 7",
              output: "partial",
              truncated: true,
              format: "text",
              session_id: "s1",
              target: %Target{session_id: "s1", block_id: "b1"},
              cleanup: :ok
            }} = Task.await(task)
  end

  test "run/3 enforces one monotonic deadline across slow creation and slow snapshot reads" do
    # 1. Slow creation exceeds :timeout -> :outcome_unknown without starting await
    {client, _conn, wire} = client()

    task = Task.async(fn -> Exec.run(client, ["/bin/true"], timeout: 60) end)
    assert_receive {:request, ^wire, %{"method" => "session.create"}}

    assert {:error, %Error{kind: :timeout, outcome: :outcome_unknown}} = Task.await(task)

    # 2. Slow snapshot read after fast exit hits the same :timeout, then cleanup gets separate budget
    {client2, conn2, wire2} = client()

    task2 =
      Task.async(fn ->
        Exec.run(client2, ["/bin/true"], timeout: 80, cleanup_timeout: 1_000)
      end)

    assert_receive {:request, ^wire2, %{"method" => "session.create", "id" => id1}}

    deliver(conn2, wire2, [
      response(
        id1,
        %{
          "session_id" => "s2",
          "initial_windows" => [%{"window_id" => "w2", "block_ids" => ["b2"], "revision" => 1}]
        },
        1
      )
    ])

    attach(conn2, wire2, "s2")

    assert_receive {:request, ^wire2,
                    %{"method" => "com.superlogical.terminal.process", "id" => id2}}

    deliver(conn2, wire2, [response(id2, %{"last_exit" => %{"exit_code" => 0}}, 2)])

    assert_receive {:request, ^wire2,
                    %{"method" => "com.superlogical.terminal.format", "id" => _id3}}

    # Do not reply to format; let the remaining execution deadline expire, then reply to cleanup
    assert_receive {:request, ^wire2, %{"method" => "session.destroy", "id" => id4}}
    deliver(conn2, wire2, [response(id4, %{}, 3)])

    assert {:error, %Error{kind: :timeout, outcome: :outcome_unknown}} = Task.await(task2)
  end

  test "run/3 preserves result and surfaces cleanup error when cleanup fails" do
    {client, conn, wire} = client()

    task = Task.async(fn -> Exec.run(client, ["/bin/true"], timeout: 1_000) end)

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

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.process", "id" => id2}}

    deliver(conn, wire, [response(id2, %{"last_exit" => %{"exit_code" => 0}}, 2)])

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.format", "id" => id3}}

    deliver(conn, wire, [response(id3, %{"content" => "done"}, 3)])

    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id4}}
    deliver(conn, wire, [error_response(id4, "busy", 503, "cannot destroy", 4)])

    assert {:ok,
            %Exec.Result{
              exit_code: 0,
              output: "done",
              cleanup: {:error, %Error{kind: :server, outcome: :server_replied}}
            }} = Task.await(task)
  end

  test "run/3 preserves both operation error and cleanup error when both fail" do
    {client, conn, wire} = client()

    task =
      Task.async(fn ->
        Exec.run(client, ["/bin/sleep", "30"], timeout: 50, cleanup_timeout: 500)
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

    assert_receive {:request, ^wire,
                    %{"method" => "com.superlogical.terminal.process", "id" => id2}}

    deliver(conn, wire, [response(id2, %{"last_exit" => nil}, 2)])

    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id3}}
    deliver(conn, wire, [error_response(id3, "internal", 500, "boom", 3)])

    assert {:error,
            %Error{
              kind: :cleanup_failed,
              reason: %{
                operation_error: %Error{kind: :timeout},
                cleanup_error: %Error{kind: :server}
              }
            }} = Task.await(task)
  end

  test "start/3 reconciles verified owned session on malformed initial_windows response" do
    {client, conn, wire} = client()

    task = Task.async(fn -> Exec.start(client, ["/bin/true"]) end)

    assert_receive {:request, ^wire, %{"method" => "session.create", "id" => id1}}

    # Rex created session s-bad, but initial_windows is malformed
    deliver(conn, wire, [
      response(id1, %{"session_id" => "s-bad", "initial_windows" => [%{"bad" => true}]}, 1)
    ])

    attach(conn, wire, "s-bad")
    assert_receive {:request, ^wire, %{"method" => "session.destroy", "id" => id2}}
    deliver(conn, wire, [response(id2, %{}, 2)])

    assert {:error,
            %Error{
              kind: :invalid_response,
              reason: {:invalid_initial_windows, "s-bad"},
              outcome: :server_replied
            }} = Task.await(task)
  end

  test "start/3 closes a window whose block list is malformed and leaves its session alone" do
    {client, conn, wire} = client()

    task =
      Task.async(fn ->
        Exec.start(client, ["/bin/true"], session_id: "s1", cleanup_timeout: 5_000)
      end)

    attach(conn, wire, "s1")
    assert_receive {:request, ^wire, %{"method" => "session.new_window", "id" => id1}}

    deliver(conn, wire, [
      response(id1, %{"window_id" => "w-bad", "block_ids" => [""], "revision" => 2}, 1)
    ])

    assert_receive {:request, ^wire,
                    %{
                      "method" => "session.close_window",
                      "id" => id2,
                      "payload" => %{"session_id" => "s1", "window_id" => "w-bad"}
                    }}

    deliver(conn, wire, [response(id2, %{"revision" => 3}, 2)])

    assert {:error, %Error{kind: :invalid_response, outcome: :server_replied}} = Task.await(task)
    refute_receive {:request, ^wire, %{"method" => "session.destroy"}}, 50
  end

  test "malformed windows remain a two-element error for direct window callers" do
    {client, conn, wire} = client()
    ws = %RexEx.Workspace{client: client, session_id: "s1", ownership: :borrowed}

    for {call, index} <-
          Enum.with_index([
            fn -> RexEx.Windows.create(client, "s1", RexEx.Layout.terminal()) end,
            fn -> RexEx.Workspace.new_window(ws, RexEx.Layout.terminal()) end
          ]) do
      task = Task.async(call)
      if index == 0, do: attach(conn, wire, "s1")
      assert_receive {:request, ^wire, %{"method" => "session.new_window", "id" => id}}

      deliver(conn, wire, [
        response(id, %{"window_id" => "w-bad", "block_ids" => [""], "revision" => 2}, 1)
      ])

      assert {:error, %Error{kind: :invalid_response}} = Task.await(task)
    end
  end

  test "start/3 in an existing session closes only its window on cancel/1 and rejects stale epoch" do
    handler = fn
      "session.attach", %{"session_id" => sid}, state ->
        {:reply, %{"client_id" => "c1", "view" => %{"session_id" => sid, "revision" => 1}}, state}

      "session.new_window", _payload, state ->
        {:reply, %{"window_id" => "w2", "block_ids" => ["b2"], "revision" => 2}, state}

      "com.superlogical.terminal.write", _payload, state ->
        {:reply, %{"bytes_written" => 1}, state}
    end

    {socket, server} = ConformanceServer.start(revision: 31, accepts: 2, handler: handler)
    client = start_supervised!({RexEx, socket: socket, reconnect_min: 20, reconnect_max: 50})
    assert :ok = RexEx.await_ready(client)

    assert {:ok, %Exec.Handle{owned_session: false, window_id: "w2"} = handle} =
             Exec.start(client, ["/bin/sleep", "30"], session_id: "s1")

    assert {:ok, 1} = Exec.interrupt(handle)

    # Drop connection and reconnect on epoch 2 -> stale handle must NOT send session.close_window
    ConformanceServer.drop_connection(server)
    wait_for_epoch(client, 2)

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} = Exec.cancel(handle)
  end

  test "validates command and options before sending any RPC" do
    assert {:error, %Error{kind: :invalid_input}} = Exec.run(self(), [])
    assert {:error, %Error{kind: :invalid_input}} = Exec.run(self(), [""])
    assert {:error, %Error{kind: :invalid_input}} = Exec.run(self(), "echo hi")
    assert {:error, %Error{kind: :invalid_options}} = Exec.run(self(), ["/bin/true"], bogus: 1)

    assert {:error, %Error{kind: :invalid_options}} =
             Exec.run(self(), ["/bin/true"], max_bytes: 0)

    assert {:error, %Error{kind: :invalid_options}} = Exec.run(self(), ["/bin/true"], timeout: 0)

    assert {:error, %Error{kind: :invalid_options}} =
             Exec.run(self(), ["/bin/true"], cleanup_timeout: 0)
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

  defp error_response(id, code, status, message, seq) do
    %{
      "type" => "response",
      "id" => id,
      "seq" => seq,
      "error" => %{"code" => code, "status" => status, "message" => message}
    }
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
