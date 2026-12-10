defmodule RexEx.Live.ResumeTest do
  use ExUnit.Case

  alias RexEx.{Error, Events, Layout, Sessions, Terminals}

  @moduletag :live

  for revision <- [30, 31] do
    test "resumes a Rex control client but invalidates event subscriptions on revision #{revision}" do
      client =
        start_supervised!(
          {RexEx,
           socket: System.fetch_env!("REXEX_SOCKET"),
           resume: true,
           api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)
      assert {:ok, session} = Sessions.create(client, label: unique("rexex-control-resume"))

      try do
        assert {:ok, sub, %{client_id: id}} = Events.subscribe_session(client, session.id)
        assert %{epoch: previous} = RexEx.connection_status(client)

        {RexEx.Connection, conn, :worker, _modules} =
          List.keyfind(Supervisor.which_children(client), RexEx.Connection, 0)

        interrupt(conn)

        assert_receive {:rex_ex, ^sub, {:error, %Error{kind: :event_loss}}}, 2_000
        assert :ok = RexEx.await_ready(client)
        assert %{epoch: now, resume: :resumed} = RexEx.connection_status(client)
        assert now > previous

        assert {:ok, %{"session_id" => sid}} =
                 RexEx.call(client, "session.view", %{"session_id" => session.id})

        assert sid == session.id
        assert {:ok, %{client_id: ^id}} = Sessions.attach(client, session.id)
      after
        assert :ok = Sessions.destroy(client, session.id)
      end
    end

    test "resumes a terminal data socket during a blocked shell command on revision #{revision}" do
      client =
        start_supervised!(
          {RexEx,
           socket: System.fetch_env!("REXEX_SOCKET"),
           resume: true,
           api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)
      layout = Layout.terminal(shell: "none", command: ["/bin/sh"], exit_on_completion: false)
      label = unique("rexex-data-resume")
      assert {:ok, session} = Sessions.create(client, label: label, layout: layout)

      try do
        assert [%{blocks: [target]}] = session.initial_windows
        assert {:ok, {owner, ref} = stream} = Terminals.subscribe_stream(client, target)
        assert_receive {:rex_ex, ^ref, {:ready, _meta}}, 3_000

        assert {:ok, _bytes} =
                 Terminals.write_line(
                   client,
                   target,
                   "printf '%s%s\\n' '#{label}' '-before'; read ignored; printf '%s%s\\n' '#{label}' '-after'; exit 0"
                 )

        assert :ok = read_until(stream, label <> "-before")
        interrupt(owner)
        assert_receive {:rex_ex, ^ref, {:resumed, %{offset: offset}}}, 4_000
        assert offset > 0
        assert {:ok, _bytes} = Terminals.write_line(client, target, "continue")
        assert :ok = read_until(stream, label <> "-after")
        assert {:ok, %{"exit_code" => 0}} = Terminals.wait_for_exit(client, target)
        assert :ok = Terminals.unsubscribe_stream(stream)
      after
        assert :ok = Sessions.destroy(client, session.id)
      end
    end
  end

  defp interrupt(owner) do
    :sys.replace_state(owner, fn state ->
      socket = Mint.HTTP.get_socket(state.socket.http)
      :ok = :gen_tcp.close(socket)
      send(self(), {:tcp_closed, socket})
      state
    end)
  end

  defp read_until(stream, marker),
    do: read_until(stream, marker, "", System.monotonic_time(:millisecond) + 3_000)

  defp read_until({_pid, ref} = stream, marker, acc, deadline) when byte_size(acc) <= 65_536 do
    if :binary.match(acc, marker) == :nomatch do
      receive do
        {:rex_ex, ^ref, {:data, bytes}} ->
          :ok = Terminals.ack_stream(stream)
          read_until(stream, marker, acc <> bytes, deadline)

        {:rex_ex, ^ref, {:error, _error} = error} ->
          error
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :timeout}
      end
    else
      :ok
    end
  end

  defp read_until(_stream, _marker, _acc, _deadline), do: {:error, :limit}

  defp unique(prefix),
    do: prefix <> "-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
end
