defmodule RexEx.FleetTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Events, Fleet, Target, Terminals}
  alias RexEx.Test.FakeTransport

  test "separates colliding target IDs, mixed revisions and independent client failures" do
    fleet = start_supervised!({Fleet, max_clients: 2})
    {a, conn_a, wire_a} = add(fleet, "a", 30)
    {b, _conn_b, _wire_b} = add(fleet, "b", 31)

    assert {:ok, first} = Target.bind(a, "s", "b")
    assert {:ok, second} = Target.bind(b, "s", "b")
    assert first != second

    assert {:error, %Error{kind: :foreign_target, outcome: :not_sent}} =
             Terminals.write(b, first, "fixture")

    assert {:error, %Error{kind: :unscoped_target}} =
             Terminals.write(b, %Target{session_id: "s", block_id: "b"}, "fixture")

    assert {:ok, ref} = Events.subscribe(a)
    assert {:error, %Error{kind: :subscription_lost}} = Events.ack(b, ref)

    assert {:error, %Error{kind: :client_limit}} =
             Fleet.add(fleet, "full", socket: "/unused.sock")

    assert {:error, %Error{kind: :alias_in_use}} = Fleet.add(fleet, "a", socket: "/unused.sock")

    send(conn_a, {:drop, wire_a})
    assert_receive {:rex_ex, ^ref, {:error, %Error{kind: :event_loss}}}
    assert %{phase: :ready, revision: 31} = RexEx.connection_status(b)
    assert_receive {:dial, dial}
    send(dial, {:open, 30})
    assert :ok = RexEx.await_ready(a)
    assert {:error, %Error{kind: :connection_changed}} = Terminals.write(a, first, "fixture")

    assert :ok = Fleet.remove(fleet, "a")
    assert {:error, %Error{kind: :unknown_alias}} = Fleet.lookup(fleet, "a")
    assert {:ok, ^b} = Fleet.lookup(fleet, "b")
  end

  test "bounded fan-out returns partial status and cancels a stalled host's pending RPC" do
    fleet = start_supervised!({Fleet, []}, restart: :temporary)
    {a, conn_a, wire_a} = add(fleet, "a", 30)
    {b, _conn_b, wire_b} = add(fleet, "b", 31)
    task = Task.async(fn -> Fleet.status(fleet, timeout: 500, max_concurrency: 1) end)
    assert_receive {:request, ^wire_a, %{"method" => "server.status", "id" => id}}
    refute_received {:request, ^wire_b, _request}

    send(
      conn_a,
      {:receive, wire_a,
       [
         %{
           "type" => "response",
           "id" => id,
           "seq" => 0,
           "payload" => %{"instance_id" => "server-a"}
         }
       ]}
    )

    assert_receive {:request, ^wire_b, %{"method" => "server.status"}}

    assert {:ok,
            %{
              "a" => {:ok, %{"instance_id" => "server-a"}},
              "b" => {:error, %Error{kind: :timeout}}
            }} =
             Task.await(task)

    ref_a = Process.monitor(a)
    ref_b = Process.monitor(b)
    assert :ok = Fleet.stop(fleet)
    assert_receive {:DOWN, ^ref_a, :process, ^a, _reason}
    assert_receive {:DOWN, ^ref_b, :process, ^b, _reason}
  end

  defp add(fleet, name, revision) do
    assert {:ok, client} =
             Fleet.add(fleet, name,
               socket: FakeTransport.path(),
               transport: FakeTransport,
               api_revision: revision,
               reconnect_min: 5,
               reconnect_max: 20
             )

    assert_receive {:dial, dial}
    send(dial, {:open, revision})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end
end
