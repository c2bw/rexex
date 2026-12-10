alias RexEx.Fleet

{:ok, fleet} = Fleet.start_link()

try do
  for {name, env} <- [{"first", "REXEX_SOCKET"}, {"second", "REXEX_SECOND_SOCKET"}] do
    {:ok, client} = Fleet.add(fleet, name, socket: System.fetch_env!(env))
    :ok = RexEx.await_ready(client)
  end

  {:ok, results} = Fleet.status(fleet)

  Enum.each(results, fn
    {name, {:ok, %{"session_count" => count}}} -> IO.puts("#{name}: #{count} sessions")
    {name, {:error, error}} -> IO.puts("#{name}: #{Exception.message(error)}")
  end)
after
  :ok = Fleet.stop(fleet)
end
