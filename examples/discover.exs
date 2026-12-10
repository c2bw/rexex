alias RexEx.{Clients, Sessions, Target, Terminals}

{:ok, client} = RexEx.start_link(socket: System.fetch_env!("REXEX_SOCKET"))

try do
  :ok = RexEx.await_ready(client)
  {:ok, %{"clients" => clients}} = Clients.list(client)
  IO.puts("Connected clients: #{length(clients || [])}")

  {:ok, sessions} = Sessions.list(client)

  Enum.each(sessions, fn %{"session_id" => session_id} ->
    {:ok, %{"blocks" => blocks}} = Sessions.blocks(client, session_id)

    Enum.each(blocks || [], fn
      %{"block_id" => block_id, "creator_name" => "com.superlogical.terminal"} ->
        target = %Target{session_id: session_id, block_id: block_id}
        IO.inspect(Terminals.program_status(client, target), label: "Reported program status")

      _other ->
        :ok
    end)
  end)
after
  :ok = RexEx.stop(client)
end
