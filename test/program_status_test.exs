defmodule RexEx.ProgramStatusTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Event, Layout, ProgramStatus, Target, Terminals}
  alias RexEx.Test.FakeTransport

  describe "ProgramStatus.from_map/2 and apply_event/2" do
    test "decodes valid records and normalizes unknown state and kind per Rex schema" do
      raw = %{
        "id" => "build/test",
        "state" => "working",
        "updated_at" => "2026-12-10T21:00:00Z",
        "app" => "mix",
        "effective_app" => "mix",
        "msg" => "Running tests",
        "title" => "ExUnit",
        "progress" => 42,
        "owner" => %{"pid" => 1234, "name" => "beam.smp"}
      }

      assert {:ok,
              %ProgramStatus{
                id: "build/test",
                state: :working,
                updated_at: "2026-12-10T21:00:00Z",
                app: "mix",
                effective_app: "mix",
                kind: nil,
                msg: "Running tests",
                title: "ExUnit",
                progress: 42,
                owner: %{pid: 1234, name: "beam.smp"},
                raw: ^raw
              }} = ProgramStatus.from_map(raw)

      root_raw = %{
        "state" => "future_state",
        "kind" => "future_kind",
        "updated_at" => "2026-12-10T21:00:01Z"
      }

      assert {:ok, %ProgramStatus{id: "", state: :idle, kind: nil, raw: ^root_raw}} =
               ProgramStatus.from_map(root_raw)

      blocked_raw = %{
        "state" => "blocked",
        "kind" => "permission",
        "updated_at" => "2026-12-10T21:00:02Z"
      }

      assert {:ok, %ProgramStatus{state: :blocked, kind: :permission}} =
               ProgramStatus.from_map(blocked_raw)
    end

    test "rejects malformed records" do
      assert {:error, %Error{kind: :invalid_response, outcome: :server_replied}} =
               ProgramStatus.from_map(%{"state" => "working"})

      assert {:error, %Error{kind: :invalid_response}} =
               ProgramStatus.from_map(%{
                 "state" => "working",
                 "updated_at" => "2026-12-10T21:00:00Z",
                 "progress" => 300
               })

      assert {:error, %Error{kind: :invalid_response}} =
               ProgramStatus.from_map(%{
                 "state" => "working",
                 "updated_at" => "2026-12-10T21:00:00Z",
                 "owner" => %{"pid" => "bad"}
               })
    end

    test "applies program_status_changed and program_status_removed events" do
      {:ok, changed} =
        Event.from_envelope(%{
          "type" => "event",
          "seq" => 1,
          "payload" => %{
            "type" => "session_event",
            "payload" => %{
              "session_id" => "s1",
              "event" => %{
                "type" => "block_event",
                "payload" => %{
                  "block_id" => "b1",
                  "creator_name" => "com.superlogical.terminal",
                  "name" => "program_status_changed",
                  "payload" => %{
                    "id" => "",
                    "reason" => "report",
                    "record" => %{
                      "state" => "working",
                      "msg" => "Compiling",
                      "updated_at" => "2026-12-10T21:00:00Z"
                    }
                  }
                }
              }
            }
          }
        })

      assert {:ok, %{"" => %ProgramStatus{id: "", state: :working, msg: "Compiling"}} = state} =
               ProgramStatus.apply_event(%{}, changed)

      {:ok, unrelated} =
        Event.from_envelope(%{
          "type" => "event",
          "seq" => 2,
          "payload" => %{"type" => "session_destroyed", "payload" => %{"session_id" => "s2"}}
        })

      assert {:ok, ^state} = ProgramStatus.apply_event(state, unrelated)

      {:ok, removed} =
        Event.from_envelope(%{
          "type" => "event",
          "seq" => 3,
          "payload" => %{
            "type" => "session_event",
            "payload" => %{
              "session_id" => "s1",
              "event" => %{
                "type" => "block_event",
                "payload" => %{
                  "block_id" => "b1",
                  "creator_name" => "com.superlogical.terminal",
                  "name" => "program_status_removed",
                  "payload" => %{"ids" => [""], "reason" => "clear"}
                }
              }
            }
          }
        })

      assert {:ok, %{}} = ProgramStatus.apply_event(state, removed)
    end
  end

  describe "ProgramStatus.list/2, index/2, and terminal input helpers" do
    test "fetches program status records and sends interrupt and key events" do
      {client, conn, wire} = client()
      assert {:ok, target} = Target.bind(client, "s1", "b1")

      task = Task.async(fn -> ProgramStatus.index(client, target) end)
      attach(conn, wire, "s1")

      assert_receive {:request, ^wire,
                      %{"method" => "com.superlogical.terminal.program_status", "id" => id}}

      deliver(conn, wire, [
        response(
          id,
          %{
            "records" => [
              %{"state" => "done", "updated_at" => "2026-12-10T21:00:00Z", "msg" => "ok"}
            ]
          },
          1
        )
      ])

      assert {:ok, %{"" => %ProgramStatus{state: :done, msg: "ok"}}} = Task.await(task)

      int_task = Task.async(fn -> Terminals.interrupt(client, target) end)

      assert_receive {:request, ^wire,
                      %{
                        "method" => "com.superlogical.terminal.write",
                        "id" => wid,
                        "payload" => %{"args" => %{"data" => <<3>>}}
                      }}

      deliver(conn, wire, [response(wid, %{"bytes_written" => 1}, 2)])
      assert {:ok, 1} = Task.await(int_task)

      key = Terminals.key_event("enter")
      assert key["key"] == "enter" and key["action"] == "press" and key["composing"] == false

      key_task = Task.async(fn -> Terminals.send_key(client, target, key) end)

      assert_receive {:request, ^wire,
                      %{
                        "method" => "client.key",
                        "id" => kid,
                        "payload" => %{"key" => ^key, "session_id" => "s1", "block_id" => "b1"}
                      }}

      deliver(conn, wire, [response(kid, %{"handled" => true}, 3)])
      assert {:ok, true} = Task.await(key_task)
    end

    test "validates key_event/2 and Layout.terminal/1 env and path_prepend" do
      assert_raise ArgumentError, fn -> Terminals.key_event("enter", unknown: true) end

      layout =
        Layout.terminal(
          shell: "none",
          command: ["/bin/sh", "-c", "true"],
          env: %{"FOO" => "bar", "NUM" => 1, "DROP" => nil, "UNSET" => false},
          path_prepend: ["/usr/local/bin"]
        )

      assert layout["block"]["options"]["env"] == %{
               "FOO" => "bar",
               "NUM" => 1,
               "DROP" => nil,
               "UNSET" => false
             }

      assert layout["block"]["options"]["path_prepend"] == ["/usr/local/bin"]

      assert_raise ArgumentError, fn ->
        Layout.terminal(env: %{"BAD" => true})
      end

      assert_raise ArgumentError, fn ->
        Layout.terminal(path_prepend: [123])
      end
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

  defp attach(conn, wire, sid) do
    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => id}}, 1_000

    deliver(conn, wire, [
      response(id, %{"client_id" => "c1", "view" => %{"session_id" => sid, "revision" => 1}}, 0)
    ])
  end

  defp deliver(conn, wire, messages), do: send(conn, {:receive, wire, messages})

  defp response(id, payload, seq),
    do: %{"type" => "response", "id" => id, "seq" => seq, "payload" => payload}
end
