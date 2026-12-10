defmodule RexEx.Examples.Infrastructure do
  alias RexEx.{Files, Fleet, Forwards, Layout, Sessions}

  def run do
    {primary, secondary} =
      {System.fetch_env!("REXEX_SOCKET"), System.fetch_env!("REXEX_SECOND_SOCKET")}

    {:ok, fleet} = Fleet.start_link()

    try do
      {:ok, first} = Fleet.add(fleet, "first", socket: primary, api_revision: 31)
      {:ok, second} = Fleet.add(fleet, "second", socket: secondary, api_revision: 30)
      :ok = RexEx.await_ready(first)
      :ok = RexEx.await_ready(second)
      {:ok, statuses} = Fleet.status(fleet)

      for {name, {:ok, %{"session_count" => count}}} <- Enum.sort(statuses) do
        IO.puts("#{name}: #{count} sessions")
      end

      nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      layout = Layout.terminal(shell: "none", command: ["/bin/sh"])

      {:ok, session} =
        Sessions.create(first, label: "rexex-infrastructure-" <> nonce, layout: layout)

      try do
        [%{blocks: [terminal]}] = session.initial_windows
        forward(first, session.id)
        download(first, terminal, nonce)
      after
        :ok = Sessions.destroy(first, session.id)
      end
    after
      :ok = Fleet.stop(fleet)
    end
  end

  defp forward(client, session_id) do
    opts = [:binary, active: false, ip: {127, 0, 0, 1}, exit_on_close: false]
    {:ok, listener} = :gen_tcp.listen(0, opts)

    try do
      {:ok, dest} = :inet.port(listener)

      {:ok, forward} =
        Forwards.open(client, session_id: session_id, destination: {"127.0.0.1", dest})

      try do
        echo =
          Task.async(fn ->
            {:ok, accepted} = :gen_tcp.accept(listener, 3_000)

            try do
              {:ok, <<"rex">>} = :gen_tcp.recv(accepted, 3, 3_000)
              {:error, :closed} = :gen_tcp.recv(accepted, 0, 3_000)
              :ok = :gen_tcp.send(accepted, "echo:rex")
              :ok = :gen_tcp.shutdown(accepted, :write)
            after
              :gen_tcp.close(accepted)
            end
          end)

        {"127.0.0.1", port} = forward.address
        {:ok, tcp} = :gen_tcp.connect({127, 0, 0, 1}, port, opts, 2_000)

        try do
          :ok = :gen_tcp.send(tcp, "rex")
          :ok = :gen_tcp.shutdown(tcp, :write)
          {:ok, "echo:rex"} = :gen_tcp.recv(tcp, 8, 3_000)
          {:error, :closed} = :gen_tcp.recv(tcp, 0, 3_000)
          :ok = Task.await(echo)
          IO.puts("Loopback forwarding verified")
        after
          :gen_tcp.close(tcp)
        end
      after
        :ok = Forwards.close(client, forward)
      end
    after
      :gen_tcp.close(listener)
    end
  end

  defp download(client, target, nonce) do
    dir = Path.join("/tmp", "rexex-example-" <> nonce)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)

    try do
      contents = <<0, 0xC3, 0xA9, 0xFF>>
      source = Path.join(dir, "source")
      destination = Path.join(dir, "copy")
      File.write!(source, contents)
      sha = :crypto.hash(:sha256, contents) |> Base.encode16(case: :lower)

      {:ok, %{bytes: 4, sha256: ^sha}} =
        Files.download(client, target, source, destination, sha256: sha)

      ^contents = File.read!(destination)
      IO.puts("Native file download verified")
    after
      File.rm_rf!(dir)
    end
  end
end

RexEx.Examples.Infrastructure.run()
