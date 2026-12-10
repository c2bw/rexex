alias RexEx.{Layout, Server, Sessions, Terminals}

{:ok, client} = RexEx.start_link(socket: System.fetch_env!("REXEX_SOCKET"))

try do
  :ok = RexEx.await_ready(client)
  {:ok, version} = Server.version(client)
  IO.puts("Rex #{version["rex_version"]}")

  nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  layout = Layout.terminal(shell: "none", command: ["/bin/sh"], exit_on_completion: false)
  {:ok, session} = Sessions.create(client, label: "rexex-smoke-" <> nonce, layout: layout)

  try do
    [%{blocks: [target]}] = session.initial_windows

    {:ok, _bytes} =
      Terminals.write_line(client, target, "printf '%s%s\\n' 'smoke-' '#{nonce}'; exit 0")

    {:ok, %{"content" => output}} = Terminals.wait_for_output(client, target, "smoke-" <> nonce)
    {:ok, %{"exit_code" => 0}} = Terminals.wait_for_exit(client, target)
    IO.puts(output)
  after
    :ok = Sessions.destroy(client, session.id)
  end
after
  :ok = RexEx.stop(client)
end
