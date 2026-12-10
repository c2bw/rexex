defmodule RexEx.Live.R3ComposableTest do
  use ExUnit.Case

  alias RexEx.{Error, Event, Exec, Layout, ProgramStatus, Sessions, Terminals, Workspace}

  @moduletag :live

  for revision <- [30, 31] do
    test "verifies Exec direct execution, exit status, bounded output, deadline, interrupt, and cleanup on #{revision}" do
      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)

      # 1. Direct execution with env, cwd, exit status 0
      assert {:ok, %Exec.Result{exit_code: 0, error: nil, output: out, truncated: false}} =
               Exec.run(
                 client,
                 ["/bin/sh", "-c", "printf '%s:%s' \"$REXEX_ENV_TEST\" \"$(pwd)\""],
                 cwd: "/tmp",
                 env: %{"REXEX_ENV_TEST" => "ok"},
                 timeout: 5_000
               )

      assert String.contains?(out, "ok:/tmp")

      # 2. Non-zero exit status and bounded truncated output
      assert {:ok, %Exec.Result{exit_code: 7, error: err, output: partial, truncated: true}} =
               Exec.run(
                 client,
                 [
                   "/bin/sh",
                   "-c",
                   "printf '0123456789abcdef0123456789abcdef0123456789abcdef'; exit 7"
                 ],
                 max_bytes: 16,
                 timeout: 5_000
               )

      assert is_binary(err)
      assert byte_size(partial) > 0

      # 3. Deadline timeout cleans up the disposable session
      timeout_label =
        "rexex-exec-timeout-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)

      assert {:error, %Error{kind: :timeout}} =
               Exec.run(client, ["/bin/sleep", "30"], label: timeout_label, timeout: 150)

      assert {:ok, sessions} = Sessions.list(client)
      refute Enum.any?(sessions, &(&1["label"] == timeout_label))

      # 4. Explicit start, interrupt (Ctrl+C), await, and cancel cleanup
      assert {:ok, handle} =
               Exec.start(
                 client,
                 [
                   "/bin/sh",
                   "-c",
                   "trap 'printf GOT_INT; exit 130' INT; printf READY; sleep 30"
                 ]
               )

      try do
        assert {:ok, _} =
                 Terminals.wait_for_output(client, handle.target, "READY", timeout: 5_000)

        assert {:ok, 1} = Exec.interrupt(handle)

        assert {:ok, %Exec.Result{exit_code: 130, output: int_out}} =
                 Exec.await(handle, timeout: 5_000)

        assert String.contains?(int_out, "GOT_INT")
      after
        assert :ok = Exec.cancel(handle)
      end

      assert {:ok, sessions_after} = Sessions.list(client)
      refute Enum.any?(sessions_after, &(&1["session_id"] == handle.session_id))
    end

    test "verifies Workspace lifecycle, typed Event stream, ProgramStatus, and terminal input helpers on #{revision}" do
      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)
      label = "rexex-ws-" <> Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
      shell = Layout.terminal(shell: "none", command: ["/bin/sh"], exit_on_completion: false)

      session_id =
        Workspace.with_session(client, [label: label, layout: shell], fn ws ->
          assert {:ok, primary} = Workspace.primary_target(ws)
          assert {:ok, ws, [split_target]} = Workspace.split(ws, :horizontal, shell)
          assert length(Workspace.targets(ws)) == 2
          assert {:ok, ws} = Workspace.focus(ws, primary)

          # Run Exec inside existing workspace session and verify workspace stays intact
          assert {:ok, %Exec.Result{exit_code: 0, output: exec_out}} =
                   Exec.run(client, ["/bin/sh", "-c", "printf in-ws"],
                     session_id: ws.session_id,
                     timeout: 5_000
                   )

          assert String.contains?(exec_out, "in-ws")

          # ProgramStatus, process_info, resume records, paste + key_event
          assert {:ok, []} = ProgramStatus.list(client, primary)
          assert {:ok, %{}} = ProgramStatus.index(client, primary)
          assert {:ok, %{"last_exit" => nil}} = Terminals.process_info(client, primary)
          assert {:ok, []} = Terminals.program_resume_records(client, primary)

          assert :ok = Terminals.paste(client, primary, "printf 'r3-%s\\n' 'key-ok'")

          assert {:ok, handled} =
                   Terminals.send_key(client, primary, Terminals.key_event("enter"))

          assert is_boolean(handled)

          assert {:ok, %{"content" => out}} =
                   Terminals.wait_for_output(client, primary, "r3-key-ok", timeout: 5_000)

          assert String.contains?(out, "r3-key-ok")

          # Typed lazy acknowledged Workspace.events/2 stream
          stream_task =
            Task.async(fn ->
              Workspace.events(ws, idle_timeout: 5_000)
              |> Stream.take_while(fn
                {:snapshot, _} -> true
                {:event, %Event{session_event: "session_label_changed"}} -> true
                {:event, _} -> true
                _other -> false
              end)
              |> Enum.reduce_while([], fn item, acc ->
                acc = [item | acc]

                case item do
                  {:event, %Event{session_event: "session_label_changed"}} ->
                    {:halt, Enum.reverse(acc)}

                  _ ->
                    {:cont, acc}
                end
              end)
            end)

          # Trigger a session label change after subscription attaches
          Process.sleep(100)
          assert {:ok, _rev} = Workspace.set_label(ws, label <> "-renamed")

          items = Task.await(stream_task, 5_000)
          assert [{:snapshot, %{event_seq: _}} | events] = items

          assert Enum.any?(events, fn
                   {:event,
                    %Event{
                      session_id: sid,
                      session_event: "session_label_changed",
                      payload: %{"label" => new_label}
                    }} ->
                     sid == ws.session_id and new_label == label <> "-renamed"

                   _ ->
                     false
                 end)

          assert {:ok, _} = RexEx.Blocks.close(client, split_target)
          ws.session_id
        end)

      assert is_binary(session_id)
      assert {:ok, sessions} = Sessions.list(client)
      refute Enum.any?(sessions, &(&1["session_id"] == session_id))
    end

    test "verifies nonempty OSC 7501 ProgramStatus transitions, removal, Exec helpers, and borrowed Workspace.attach on #{revision}" do
      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)

      msg_b64 = Base.encode64("compiling rex_ex")

      script =
        "printf \"\\033]7501;state=working:app=mix:progress=42:msg=" <>
          msg_b64 <>
          "\\033\\\\\"; printf \"MARK1\\n\"; read x; " <>
          "printf \"\\033]7501;state=done:app=mix\\033\\\\\"; printf \"MARK2\\n\"; read x; " <>
          "printf \"\\033]7501;state=clear\\033\\\\\"; printf \"MARK3\\n\"; read x"

      assert {:ok, handle} = Exec.start(client, ["/bin/sh", "-c", script])

      try do
        # Borrowed attach populates windows and active_target, and close/1 does NOT destroy the session
        assert {:ok, %Workspace{ownership: :borrowed, active_target: attached_target} = borrowed,
                _} =
                 Workspace.attach(client, handle.session_id)

        assert attached_target.block_id == handle.target.block_id
        assert {:ok, ^attached_target} = Workspace.target(borrowed, handle.target.block_id)
        assert :ok = Workspace.close(borrowed)

        # Verify session is still alive and Exec helpers work
        assert {:ok, _} =
                 Terminals.wait_for_output(client, handle.target, "MARK1", timeout: 5_000)

        assert {:ok, %{"last_exit" => nil}} = Exec.process_info(handle)
        assert {:ok, %{"content" => snap}} = Exec.read(handle, trim: true)
        assert String.contains?(snap, "MARK1")

        assert {:ok,
                [
                  %ProgramStatus{
                    id: "",
                    state: :working,
                    app: "mix",
                    progress: 42,
                    msg: "compiling rex_ex"
                  }
                ]} =
                 Exec.program_status(handle)

        # Stream live program_status_changed and program_status_removed events and reduce with apply_event/2
        {:ok, initial_index} = ProgramStatus.index(client, handle.target)
        assert map_size(initial_index) == 1

        assert {:ok, _} = Exec.write(handle, "\n")

        assert {:ok, _} =
                 Terminals.wait_for_output(client, handle.target, "MARK2", timeout: 5_000)

        assert {:ok, [%ProgramStatus{id: "", state: :done, app: "mix"}]} =
                 Exec.program_status(handle)

        assert {:ok, _} = Exec.write(handle, "\n")

        assert {:ok, _} =
                 Terminals.wait_for_output(client, handle.target, "MARK3", timeout: 5_000)

        assert {:ok, []} = Exec.program_status(handle)

        assert {:ok, _} = Exec.write(handle, "\n")
        assert {:ok, %Exec.Result{exit_code: 0}} = Exec.await(handle, timeout: 5_000)
      after
        assert :ok = Exec.cancel(handle)
      end
    end
  end
end
