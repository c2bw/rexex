defmodule RexEx.WorkspaceTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Layout, Session, Sessions, Target, Terminals, Window}
  alias RexEx.Test.FakeTransport

  test "builds a terminal layout and normalizes create results from the revision 31 wire shape" do
    {client, conn, ref} = client()

    terminal =
      Layout.terminal(
        cwd: "/tmp/with spaces",
        shell: "none",
        command: ["/bin/sh"],
        exit_on_completion: false
      )

    layout = Layout.vertical(terminal, Layout.terminal(), ratio: 0.6)
    task = Task.async(fn -> Sessions.create(client, label: "fixture", layout: layout) end)

    assert_receive {:request, ^ref, request}

    assert request == %{
             "id" => "1",
             "type" => "request",
             "method" => "session.create",
             "payload" => %{
               "label" => "fixture",
               "initial_windows" => [
                 %{
                   "layout" => %{
                     "split" => %{
                       "direction" => "vertical",
                       "ratio" => 0.6,
                       "before" => %{
                         "block" => %{
                           "flavor" => "com.superlogical.terminal.shell",
                           "options" => %{
                             "cwd" => "/tmp/with spaces",
                             "shell" => "none",
                             "command" => ["/bin/sh"],
                             "exit" => %{"on_completion" => false}
                           }
                         }
                       },
                       "after" => %{"block" => %{"flavor" => "com.superlogical.terminal.shell"}}
                     }
                   }
                 }
               ]
             }
           }

    reply(conn, ref, request, %{
      "session_id" => "s",
      "initial_windows" => [
        %{"window_id" => "w", "block_ids" => ["a", "b"], "revision" => 1}
      ]
    })

    assert {:ok,
            %Session{
              id: "s",
              initial_windows: [
                %Window{
                  id: "w",
                  blocks: [
                    %Target{session_id: "s", block_id: "a", scope: {^client, {^conn, 1}}},
                    %Target{session_id: "s", block_id: "b"}
                  ]
                }
              ]
            }} = Task.await(task)
  end

  test "regular clients reject foreign or malformed scoped targets before requests" do
    {client, _conn, wire} = client()
    {other, _other_conn, other_wire} = client()

    assert {:ok, target} = Target.bind(client, "s", "b")

    assert {:error, %Error{kind: :foreign_target, outcome: :not_sent}} =
             Terminals.write(other, target, "fixture")

    assert {:error, %Error{kind: :invalid_target, outcome: :not_sent}} =
             Terminals.write(client, %{target | scope: {client, nil}}, "fixture")

    refute_receive {:request, ^wire, _}
    refute_receive {:request, ^other_wire, _}
  end

  test "coalesces attaches, retries a rejected attach on demand, and clears attachments on reconnect" do
    {client, conn, ref} = client()
    first = :gen_server.send_request(conn, {:attach, "s", :ensure, nil})
    second = :gen_server.send_request(conn, {:attach, "s", :meta, nil})
    assert_receive {:request, ^ref, %{"method" => "session.attach", "id" => id}}
    assert map_size(:sys.get_state(conn).pending[id].callers) == 2

    send(
      conn,
      {:receive, ref,
       [
         %{
           "type" => "response",
           "id" => id,
           "seq" => 1,
           "error" => %{"code" => "conflict", "status" => 409, "message" => "fixture"}
         }
       ]}
    )

    assert {:reply, {:error, %Error{kind: :server}}} = :gen_server.receive_response(first, 1_000)
    assert {:reply, {:error, %Error{kind: :server}}} = :gen_server.receive_response(second, 1_000)

    third = :gen_server.send_request(conn, {:attach, "s", :ensure, nil})
    assert_receive {:request, ^ref, %{"method" => "session.attach"} = request}
    reply(conn, ref, request, attachment())
    assert {:reply, {:ok, old_lease}} = :gen_server.receive_response(third, 1_000)
    assert {:ok, ^old_lease} = GenServer.call(conn, {:attach, "s", :ensure, nil})

    send(conn, {:drop, ref})
    assert_receive {:dial, worker}
    send(worker, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, ^conn, new_ref}

    assert {:error, %Error{kind: :connection_changed, outcome: :not_sent}} =
             GenServer.call(
               conn,
               {:rpc, "session.view", %{"session_id" => "s"}, nil, :raw,
                {:attached, old_lease, "s"}}
             )

    fourth = :gen_server.send_request(conn, {:attach, "s", :ensure, nil})
    assert_receive {:request, ^new_ref, %{"method" => "session.attach"} = request}
    reply(conn, new_ref, request, attachment())
    assert {:reply, {:ok, {^conn, 2}}} = :gen_server.receive_response(fourth, 1_000)
  end

  test "terminal write and read use creator method envelopes and share one attachment" do
    {client, conn, ref} = client()

    assert {:error, %Error{kind: :unscoped_target, outcome: :not_sent}} =
             Terminals.write_line(client, %Target{session_id: "s", block_id: "b"}, "hé")

    assert {:ok, target} = Target.bind(client, "s", "b")
    task = Task.async(fn -> Terminals.write_line(client, target, "hé") end)

    assert_receive {:request, ^ref,
                    %{"method" => "session.attach", "payload" => %{"session_id" => "s"}} = request}

    reply(conn, ref, request, attachment())

    assert_receive {:request, ^ref,
                    %{"method" => "com.superlogical.terminal.write", "payload" => payload} =
                      request}

    assert payload == %{"session_id" => "s", "block_id" => "b", "args" => %{"data" => "hé\n"}}
    reply(conn, ref, request, %{"bytes_written" => 4})
    assert {:ok, 4} = Task.await(task)

    task = Task.async(fn -> Terminals.read(client, target, trim: true) end)

    assert_receive {:request, ^ref,
                    %{"method" => "com.superlogical.terminal.format", "payload" => payload} =
                      request}

    assert payload == %{"session_id" => "s", "block_id" => "b", "args" => %{"trim" => true}}
    reply(conn, ref, request, %{"content" => "fixture", "future_field" => true})
    assert {:ok, %{"content" => "fixture", "future_field" => true}} = Task.await(task)

    assert {:error, %Error{kind: :invalid_options}} =
             Terminals.read(client, target, max_bytes: -1)

    assert {:error, %Error{kind: :invalid_input}} = Terminals.write(client, target, <<255>>)
  end

  test "a destroy event invalidates an attach even if its successful reply arrives later" do
    {_client, conn, wire} = client()
    attach = :gen_server.send_request(conn, {:attach, "s", :ensure, nil})
    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => id} = request}

    event = %{
      "type" => "event",
      "seq" => 1,
      "payload" => %{"type" => "session_destroyed", "payload" => %{"session_id" => "s"}}
    }

    send(conn, {:receive, wire, [event]})
    reply(conn, wire, request, attachment())

    assert {:reply, {:error, %Error{kind: :session_closed}}} =
             :gen_server.receive_response(attach, 1_000)

    assert %{pending: pending, attached: attached} = :sys.get_state(conn)
    refute Map.has_key?(pending, id)
    refute MapSet.member?(attached, "s")
  end

  test "a malformed initial window result retains the newly created session ID" do
    {client, conn, wire} = client()
    task = Task.async(fn -> Sessions.create(client, layout: Layout.terminal()) end)
    assert_receive {:request, ^wire, %{"method" => "session.create"} = request}
    reply(conn, wire, request, %{"session_id" => "s", "initial_windows" => false})

    assert {:error, %Error{kind: :invalid_response, reason: {:invalid_initial_windows, "s"}}} =
             Task.await(task)
  end

  defp client do
    path = FakeTransport.path()

    client =
      start_supervised!(
        {RexEx, socket: path, transport: FakeTransport, reconnect_min: 5, reconnect_max: 20},
        id: path
      )

    assert_receive {:dial, worker}
    send(worker, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, ref}
    {client, conn, ref}
  end

  defp attachment,
    do: %{"client_id" => "client:fixture", "view" => %{"session_id" => "s", "revision" => 1}}

  defp reply(conn, ref, %{"id" => id}, payload),
    do:
      send(
        conn,
        {:receive, ref, [%{"type" => "response", "id" => id, "seq" => 0, "payload" => payload}]}
      )
end
