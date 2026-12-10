defmodule RexEx.Live.ForwardsTest do
  use ExUnit.Case

  alias RexEx.{Error, Forwards, Sessions}

  @moduletag :live

  for revision <- [30, 31] do
    test "relays several loopback sockets with client and server half-close on revision #{revision}" do
      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)
      assert {:ok, session} = Sessions.create(client, label: unique())
      {listener, destination} = echo_listener()
      workers = for _ <- 1..2, do: Task.async(fn -> echo(listener) end)

      try do
        options = [session_id: session.id, destination: {"127.0.0.1", destination}]
        assert {:ok, forward} = Forwards.open(client, options)
        assert {"127.0.0.1", port} = forward.address

        assert {:ok, %{"blocks" => [owned]}} = Sessions.blocks(client, session.id)
        assert owned["block_id"] == forward.target.block_id
        assert owned["creator_name"] == "com.superlogical.tunnel"
        assert String.starts_with?(owned["label"], "rexex-forward-")

        assert {:error, %Error{kind: :listen_failed, reason: :eaddrinuse}} =
                 Forwards.open(client, Keyword.put(options, :listen, forward.address))

        foreign = Task.async(fn -> Forwards.close(client, forward) end)
        assert {:error, %Error{kind: :foreign_forward}} = Task.await(foreign)

        bodies = ["fixture-one", :binary.copy(<<0, 0xC3, 0xA9, 0xFF>>, 17_000)]

        bodies
        |> Task.async_stream(
          fn body ->
            assert {:ok, tcp} =
                     :gen_tcp.connect(
                       {127, 0, 0, 1},
                       port,
                       [:binary, active: false, exit_on_close: false],
                       2_000
                     )

            try do
              assert :ok = :gen_tcp.send(tcp, body)
              assert :ok = :gen_tcp.shutdown(tcp, :write)
              assert {:ok, reply} = read_to_fin(tcp, [])
              assert reply == "echo:" <> body
            after
              :gen_tcp.close(tcp)
            end
          end,
          timeout: 8_000
        )
        |> Enum.each(fn {:ok, _value} -> :ok end)

        Enum.each(workers, &Task.await/1)
        assert :ok = Forwards.close(client, forward)

        assert {:error, :econnrefused} =
                 :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1_000)

        assert {:ok, %{"blocks" => blocks}} = Sessions.blocks(client, session.id)
        assert blocks in [nil, []]
      after
        :gen_tcp.close(listener)
        assert :ok = Sessions.destroy(client, session.id)
      end
    end
  end

  test "owner cancellation closes the listener and removes only its detached block" do
    client = start_supervised!({RexEx, socket: System.fetch_env!("REXEX_SOCKET")})
    assert :ok = RexEx.await_ready(client)
    assert {:ok, session} = Sessions.create(client, label: unique())
    {listener, destination} = echo_listener()
    parent = self()

    try do
      owner =
        spawn(fn ->
          {:ok, forward} =
            Forwards.open(client, session_id: session.id, destination: {"127.0.0.1", destination})

          send(parent, {:forward, forward})

          receive do
            :stop -> :ok
          end
        end)

      assert_receive {:forward, forward}, 3_000
      ref = Process.monitor(forward.pid)
      send(owner, :stop)
      assert_receive {:DOWN, ^ref, :process, _, :normal}, 3_000
      assert {"127.0.0.1", port} = forward.address

      assert {:error, :econnrefused} =
               :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1_000)

      assert {:ok, %{"blocks" => blocks}} = Sessions.blocks(client, session.id)
      assert blocks in [nil, []]
    after
      :gen_tcp.close(listener)
      assert :ok = Sessions.destroy(client, session.id)
    end
  end

  test "control loss cancels the listener and reports uncertain detached-block cleanup" do
    client = start_supervised!({RexEx, socket: System.fetch_env!("REXEX_SOCKET")})
    assert :ok = RexEx.await_ready(client)
    assert {:ok, session} = Sessions.create(client, label: unique())
    {listener, destination} = echo_listener()

    try do
      assert {:ok, forward} =
               Forwards.open(client,
                 session_id: session.id,
                 destination: {"127.0.0.1", destination}
               )

      {RexEx.Connection, conn, :worker, _modules} =
        List.keyfind(Supervisor.which_children(client), RexEx.Connection, 0)

      forward_pid = forward.pid

      :sys.replace_state(conn, fn state ->
        socket = Mint.HTTP.get_socket(state.socket.http)
        :ok = :gen_tcp.close(socket)
        send(self(), {:tcp_closed, socket})
        state
      end)

      assert_receive {:rex_ex_forward, ^forward_pid,
                      {:closed, :event_loss, {:error, %Error{kind: :cleanup_unknown}}}},
                     3_000

      assert {"127.0.0.1", port} = forward.address

      assert {:error, :econnrefused} =
               :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 1_000)
    after
      :gen_tcp.close(listener)
      assert :ok = RexEx.await_ready(client)
      assert :ok = Sessions.destroy(client, session.id)
    end
  end

  defp echo_listener do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, exit_on_close: false, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    {listener, port}
  end

  defp echo(listener) do
    assert {:ok, socket} = :gen_tcp.accept(listener, 5_000)

    try do
      assert {:ok, body} = read_to_fin(socket, [])
      assert :ok = :gen_tcp.send(socket, ["echo:", body])
      assert :ok = :gen_tcp.shutdown(socket, :write)
    after
      :gen_tcp.close(socket)
    end
  end

  defp read_to_fin(tcp, acc) do
    case :gen_tcp.recv(tcp, 0, 3_000) do
      {:ok, bytes} -> read_to_fin(tcp, [bytes | acc])
      {:error, :closed} -> {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}
      {:error, _error} = error -> error
    end
  end

  defp unique, do: "rexex-forward-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
end
