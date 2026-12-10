# Run with: REXEX_SOCKET='/path/to/isolated/rex.sock' mix run examples/composable_workflow.exs
#
# Demonstrates RexEx.Exec direct execution, RexEx.Workspace lifecycle cleanup,
# lazy acknowledged RexEx.Events.stream/2, and RexEx.ProgramStatus against an
# explicit Rex Unix socket.

alias RexEx.{Event, Exec, Layout, ProgramStatus, Workspace}

socket = System.fetch_env!("REXEX_SOCKET")
{:ok, client} = RexEx.start_link(socket: socket)

try do
  :ok = RexEx.await_ready(client)

  # 1. Direct command execution with bounded output and guaranteed session cleanup
  {:ok, result} =
    Exec.run(
      client,
      ["/bin/sh", "-c", "printf 'hello from RexEx.Exec (%s)\\n' \"$DEMO_VAR\""],
      env: %{"DEMO_VAR" => "direct"},
      timeout: 5_000,
      max_bytes: 8_192
    )

  IO.puts("Exec exit=#{result.exit_code} truncated=#{result.truncated}")
  IO.puts(result.output)

  # 2. Disposable workspace with event stream and ProgramStatus inspection
  label = "rexex-composable-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
  shell = Layout.terminal(shell: "none", command: ["/bin/sh"], exit_on_completion: false)

  Workspace.with_session(client, [label: label, layout: shell], fn ws ->
    {:ok, primary} = Workspace.primary_target(ws)
    {:ok, records} = ProgramStatus.list(client, primary)
    IO.puts("Program status records: #{length(records)}")

    stream_task =
      Task.async(fn ->
        ws
        |> Workspace.events(idle_timeout: 5_000)
        |> Enum.take(2)
      end)

    Process.sleep(100)
    {:ok, _rev} = Workspace.set_label(ws, label <> "-done")

    for item <- Task.await(stream_task, 5_000) do
      case item do
        {:snapshot, %{event_seq: seq}} -> IO.puts("Event snapshot at seq=#{seq}")
        {:event, %Event{seq: seq, session_event: ev}} -> IO.puts("Event seq=#{seq} type=#{ev}")
        {:gap, error} -> IO.puts("Event gap: #{Exception.message(error)}")
        {:error, error} -> IO.puts("Event error: #{Exception.message(error)}")
      end
    end
  end)
after
  RexEx.stop(client)
end
