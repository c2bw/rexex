defmodule RexEx.TerminalStreamTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Protocol, Target, Terminals}
  alias RexEx.Test.{ControlServer, FakeTransport}

  @ticket <<0::128>>

  test "checks the binary welcome and rejects invalid handshake messages" do
    assert {:ok, %{channel_nonce: 23}} = Protocol.data_welcome(welcome())
    assert {:error, {:data_rejected, 2}} = Protocol.data_welcome(<<0x82, 2>>)
    assert {:error, :invalid_data_welcome} = Protocol.data_welcome(<<0x81, 0::248>>)
    assert {:error, :invalid_data_welcome} = Protocol.data_welcome(welcome() <> <<0>>)
  end

  test "preserves data bytes across fragmentation, answers ping, and reports a hard stream gap" do
    parent = self()
    first = <<0xFF, 0xC3>>
    last = <<0xA9, 0x1B>>

    {path, peer} =
      ControlServer.start(fn socket ->
        assert :ok = ControlServer.upgrade_data(socket)
        assert {2, <<1, @ticket::binary>>} = ControlServer.read_frame(socket)
        assert :ok = :gen_tcp.send(socket, ControlServer.frame(2, welcome()))

        assert :ok =
                 :gen_tcp.send(socket, [
                   ControlServer.frame(2, first, 0),
                   ControlServer.frame(9, "probe"),
                   ControlServer.frame(0, last)
                 ])

        assert {10, "probe"} = ControlServer.read_frame(socket)

        receive do
          :drop -> send(parent, :dropping)
        end
      end)

    client =
      start_supervised!({RexEx, socket: FakeTransport.register(path), transport: FakeTransport})

    assert_receive {:dial, dial}
    send(dial, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}

    assert {:ok, target} = Target.bind(client, "s", "b")

    assert {:ok, {_owner, ref} = subscription} =
             Terminals.subscribe_stream(client, target, credit: 1)

    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => aid}}

    reply(conn, wire, aid, %{
      "client_id" => "c",
      "view" => %{"session_id" => "s", "revision" => 1}
    })

    assert_receive {:request, ^wire,
                    %{"method" => "data.connect", "id" => did, "payload" => payload}}

    assert payload == %{
             "session_id" => "s",
             "block_id" => "b",
             "data_ref_id" => "terminal",
             "subprotocol" => "rex.data.terminal.v1"
           }

    reply(conn, wire, did, %{
      "ticket" => Base.url_encode64(@ticket, padding: false),
      "expires_in_ms" => 60_000
    })

    assert_receive {:rex_ex, ^ref, {:ready, %{channel_nonce: 23, starts_at: :beginning}}}, 2_000
    assert_receive {:rex_ex, ^ref, {:data, data}}, 2_000
    assert data == first <> last
    assert :ok = Terminals.ack_stream(subscription)

    send(peer.pid, :drop)
    assert_receive :dropping
    assert_receive {:rex_ex, ^ref, {:error, %Error{kind: :stream_loss, reason: :closed}}}
    assert :ok = Terminals.unsubscribe_stream(subscription)
    Task.await(peer)
  end

  test "shares an owner for scoped and legacy targets and waits for retirement on reconnect" do
    client =
      start_supervised!(
        {RexEx,
         socket: FakeTransport.path(),
         transport: FakeTransport,
         scope_targets: false,
         reconnect_min: 5,
         reconnect_max: 20}
      )

    assert_receive {:dial, dial}
    send(dial, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}

    assert {:ok, scoped} = Target.bind(client, "s", "b")
    legacy = %Target{session_id: "s", block_id: "b"}

    owners =
      [scoped, legacy, scoped, legacy]
      |> Task.async_stream(fn target ->
        {:ok, [epoch: epoch, deadline: deadline]} = Target.options(client, target)
        RexEx.connection_call(client, {:stream_owner, target, epoch}, deadline)
      end)
      |> Enum.map(fn {:ok, {:ok, pid}} -> pid end)

    assert [old] = Enum.uniq(owners)
    monitor = Process.monitor(old)
    assert :ok = :sys.suspend(old)

    try do
      send(conn, {:drop, wire})
      assert_receive {:dial, next}
      send(next, {:open, :ok})
      assert :ok = RexEx.await_ready(client)

      assert {:error, %Error{kind: :connection_changed}} =
               Terminals.subscribe_stream(client, scoped)

      assert {:error, %Error{kind: :stream_closing}} = Terminals.subscribe_stream(client, legacy)
    after
      :sys.resume(old)
    end

    assert_receive {:DOWN, ^monitor, :process, ^old, :normal}
    assert {:ok, {replacement, _ref}} = Terminals.subscribe_stream(client, legacy)
    refute old == replacement
  end

  defp welcome, do: <<0x81, 0::128, 0::24, 60_000::little-32, 23::little-64>>

  defp reply(conn, wire, id, payload) do
    send(
      conn,
      {:receive, wire, [%{"type" => "response", "id" => id, "seq" => 0, "payload" => payload}]}
    )
  end
end
