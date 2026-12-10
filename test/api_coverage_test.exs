defmodule RexEx.APICoverageTest do
  use ExUnit.Case, async: true

  alias RexEx.{Blocks, Clients, Error, Hosts, Layers, Layout, Target, Targets, Terminals}
  alias RexEx.Test.FakeTransport

  test "validates resolution options before admission" do
    assert {:error, %Error{kind: :invalid_query, outcome: :not_sent}} =
             Targets.resolve(self(), [:block], ["bad\nname"])

    assert {:error, %Error{kind: :invalid_options}} =
             Targets.resolve(self(), [:client, :block], ["shell"])

    assert {:error, %Error{kind: :invalid_options}} =
             Targets.complete(self(), [:session], "shell", session: "s")
  end

  test "validates response correspondence and scopes the resolved block to the replying epoch" do
    {client, conn, wire} = client()
    query = Task.async(fn -> Targets.resolve(client, [:block], ["shell"], session: "s") end)

    assert_receive {:request, ^wire,
                    %{
                      "id" => id,
                      "method" => "target.resolve",
                      "payload" => %{
                        "kinds" => ["block"],
                        "queries" => ["shell"],
                        "scope" => %{"session" => "s"}
                      }
                    }}

    reply(conn, wire, id, %{
      "results" => [
        %{
          "query" => "shell",
          "status" => "resolved",
          "target" => %{"kind" => "block", "session_id" => "s", "block_id" => "b"}
        }
      ]
    })

    assert {:ok, [%{target: %Target{scope: {^client, {^conn, 1}}}}]} = Task.await(query)

    query = Task.async(fn -> Targets.resolve(client, [:block], ["shell"]) end)
    assert_receive {:request, ^wire, %{"id" => id}}
    reply(conn, wire, id, %{"results" => [%{"query" => "other", "status" => "not_found"}]})
    assert {:error, %Error{kind: :invalid_response, outcome: :server_replied}} = Task.await(query)
  end

  test "rejects a malformed host list returned by Rex" do
    {client, conn, wire} = client()
    query = Task.async(fn -> Hosts.list(client) end)
    assert_receive {:request, ^wire, %{"id" => id, "method" => "hosts.list"}}
    reply(conn, wire, id, %{"hosts" => [17], "hash" => "fixture"})
    assert {:error, %Error{kind: :invalid_response, outcome: :server_replied}} = Task.await(query)
  end

  test "rejects malformed layer bounds and mixed-session block pairs without a call" do
    assert {:error, %Error{kind: :invalid_bounds}} =
             Layers.create(self(), "s", {0, 0, 0, 1}, Layout.terminal())

    a = %Target{session_id: "s", block_id: "a"}
    b = %Target{session_id: "elsewhere", block_id: "b"}
    assert {:error, %Error{kind: :invalid_target}} = Blocks.swap(self(), a, b)
  end

  test "paste sends one direct block event and a malformed key never reaches Rex" do
    {client, conn, wire} = client()
    assert {:ok, terminal} = Target.bind(client, "s", "b")

    assert {:error, %Error{kind: :invalid_payload, outcome: :not_sent}} =
             Clients.key(client, terminal, %{"key" => "enter"})

    paste = Task.async(fn -> Terminals.paste(client, terminal, "text\n") end)
    assert_receive {:request, ^wire, %{"id" => attach, "method" => "session.attach"}}

    reply(conn, wire, attach, %{
      "client_id" => "c",
      "view" => %{"session_id" => "s", "revision" => 1}
    })

    assert_receive {:request, ^wire,
                    %{
                      "id" => id,
                      "method" => "block.event",
                      "payload" => %{
                        "session_id" => "s",
                        "block_id" => "b",
                        "event" => %{"type" => "paste", "payload" => %{"text" => "text\n"}}
                      }
                    }}

    reply(conn, wire, id, %{})
    assert :ok = Task.await(paste)
    refute_receive {:request, ^wire, _}
  end

  test "generated layer requests reject an invalid rectangle even through the low-level binding" do
    {client, _conn, wire} = client()

    assert {:error, %Error{kind: :invalid_payload, outcome: :not_sent}} =
             RexEx.Generated.Revision31.session_resize_layer(client, %{
               "session_id" => "s",
               "layer_id" => "l",
               "bounds" => [0, 0, 1]
             })

    refute_receive {:request, ^wire, _}
  end

  defp client do
    client = start_supervised!({RexEx, socket: FakeTransport.path(), transport: FakeTransport})
    assert_receive {:dial, dial}
    send(dial, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end

  defp reply(conn, wire, id, payload) do
    send(
      conn,
      {:receive, wire, [%{"type" => "response", "id" => id, "seq" => 0, "payload" => payload}]}
    )
  end
end
