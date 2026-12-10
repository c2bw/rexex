defmodule RexEx.CapabilitiesTest do
  use ExUnit.Case, async: true

  alias RexEx.{Capabilities, Error, Server}
  alias RexEx.Test.FakeTransport

  test "rejects a revision outside the verified options" do
    assert {:error, %Error{kind: :unsupported_revision}} =
             RexEx.start_link(socket: "/fixture.sock", api_revision: 32)
  end

  test "reports absence only for the newest server catalog and refreshes after a different contract" do
    {client, conn, wire} = client(31)
    task = Task.async(fn -> Server.capabilities(client) end)
    status(conn, wire, "instance-one")
    help(conn, wire, %{"methods" => [%{"name" => "session.list"}], "block_types" => []})
    assert {:ok, first} = Task.await(task)
    assert first.introspection == :negotiated_catalog
    assert Capabilities.supports?(first, "session.list")
    assert Capabilities.availability(first, "absent") == :unsupported

    send(conn, {:drop, wire})
    assert_receive {:dial, dial}
    send(dial, {:open, 30})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, ^conn, second_wire}
    task = Task.async(fn -> Server.capabilities(client) end)
    status(conn, second_wire, "instance-two")
    help(conn, second_wire, %{"methods" => [%{"name" => "server.version"}], "block_types" => []})
    assert {:ok, second} = Task.await(task)
    assert second.identity.instance_id == "instance-two"
    assert second.epoch == first.epoch + 1
    assert second.revision == 30
    assert second.introspection == :server_catalog
    assert Capabilities.availability(second, "session.list") == :unknown
  end

  test "rejects incompatible native schemas and distinguishes unavailable introspection" do
    {client, conn, wire} = client(31)
    task = Task.async(fn -> Server.capabilities(client) end)
    status(conn, wire, "instance")
    help(conn, wire, %{"methods" => [%{"name" => "a"}, %{"name" => "a"}], "block_types" => []})
    assert {:error, %Error{kind: :incompatible_schema}} = Task.await(task)

    task = Task.async(fn -> Server.capabilities(client) end)
    status(conn, wire, "instance")
    assert_receive {:request, ^wire, %{"method" => "help.all", "id" => id}}

    send(
      conn,
      {:receive, wire,
       [
         %{
           "type" => "response",
           "id" => id,
           "seq" => 0,
           "error" => %{"code" => "method_not_found", "message" => "fixture", "status" => 404}
         }
       ]}
    )

    assert {:ok, %Capabilities{introspection: :unavailable} = caps} = Task.await(task)
    assert Capabilities.availability(caps, "session.list") == :unknown
  end

  defp client(revision) do
    client =
      start_supervised!(
        {RexEx,
         socket: FakeTransport.path(),
         transport: FakeTransport,
         reconnect_min: 5,
         reconnect_max: 20}
      )

    assert_receive {:dial, dial}
    send(dial, {:open, revision})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end

  defp status(conn, wire, identity) do
    assert_receive {:request, ^wire, %{"method" => "server.status", "id" => id}}
    respond(conn, wire, id, %{"instance_id" => identity})
  end

  defp help(conn, wire, payload) do
    assert_receive {:request, ^wire, %{"method" => "help.all", "id" => id}}
    respond(conn, wire, id, payload)
  end

  defp respond(conn, wire, id, payload),
    do:
      send(
        conn,
        {:receive, wire, [%{"type" => "response", "id" => id, "seq" => 0, "payload" => payload}]}
      )
end
