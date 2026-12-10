defmodule RexEx.InstrumentationTest do
  use ExUnit.Case, async: true

  alias RexEx.Test.FakeTransport

  test "a slow telemetry handler cannot block the socket owner and sees only bounded labels" do
    :ok = RexEx.Instrumentation.available(true)
    parent = self()
    id = make_ref()

    :ok = :telemetry.attach(id, [:rex_ex, :rpc, :stop], &__MODULE__.handler/4, parent)
    on_exit(fn -> :telemetry.detach(id) end)

    client =
      start_supervised!(
        {RexEx, socket: FakeTransport.path(), transport: FakeTransport, telemetry: true}
      )

    assert_receive {:dial, dial}
    send(dial, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}

    task =
      Task.async(fn ->
        RexEx.call(client, "sensitive-custom-method", %{"data" => "sensitive-content"})
      end)

    assert_receive {:request, ^wire, %{"id" => request_id}}
    reply(conn, wire, request_id)
    assert {:ok, %{}} = Task.await(task)

    assert_receive {:metric, emitter, %{duration: duration, pending: 0},
                    %{operation: :rpc, outcome: :ok} = metadata}

    assert duration >= 0 and map_size(metadata) == 2

    next = Task.async(fn -> RexEx.call(client, "server.version") end)
    assert_receive {:request, ^wire, %{"id" => request_id}}
    reply(conn, wire, request_id)
    assert {:ok, %{}} = Task.await(next)
    assert {:ok, %{pending: 0, mailbox_depth: depth}} = RexEx.stats(client)
    assert depth < 128
    send(emitter, :unblock)
  end

  def handler(_event, measurements, metadata, owner) do
    send(owner, {:metric, self(), measurements, metadata})

    receive do
      :unblock -> :ok
    after
      2_000 -> :ok
    end
  end

  defp reply(conn, wire, id) do
    send(
      conn,
      {:receive, wire, [%{"type" => "response", "seq" => 0, "id" => id, "payload" => %{}}]}
    )
  end
end
