alias RexEx.{Layout, Sessions, Terminals}

socket = System.fetch_env!("REXEX_SOCKET")
{:ok, client} = RexEx.start_link(socket: socket)

try do
  :ok = RexEx.await_ready(client)
  label = "rexex-concurrent-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  shell = Layout.terminal(shell: "none", command: ["/bin/sh"], exit_on_completion: false)
  {:ok, session} = Sessions.create(client, label: label, layout: Layout.horizontal(shell, shell))

  try do
    [%{blocks: blocks}] = session.initial_windows

    blocks
    |> Enum.with_index(1)
    |> Task.async_stream(
      fn {target, index} ->
        marker = label <> "-#{index}"
        # The complete marker is absent from both the command and its echo.
        input = "printf '%s%s\\n' '#{label}' '-#{index}'; exit 0"

        with {:ok, _bytes} <- Terminals.write_line(client, target, input),
             {:ok, %{"content" => output}} <- Terminals.wait_for_output(client, target, marker),
             {:ok, %{"exit_code" => 0}} <- Terminals.wait_for_exit(client, target) do
          {:ok, {target.block_id, output}}
        end
      end,
      ordered: false,
      timeout: 15_000
    )
    |> Enum.each(fn {:ok, {:ok, {id, output}}} ->
      IO.puts("#{id}\n#{output}")
    end)
  after
    :ok = Sessions.destroy(client, session.id)
  end
after
  :ok = RexEx.stop(client)
end
