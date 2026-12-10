defmodule RexEx.Live.WaitsTest do
  use ExUnit.Case

  alias RexEx.{Events, Layout, Sessions, Terminals}

  @moduletag :live

  test "independent terminal tasks produce observable output and exit" do
    client = start_supervised!({RexEx, socket: System.fetch_env!("REXEX_SOCKET")})
    assert :ok = RexEx.await_ready(client)
    terminal = Layout.terminal(shell: "none", command: ["/bin/sh"], exit_on_completion: false)
    label = "rexex-waits-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    assert {:ok, session} =
             Sessions.create(client, label: label, layout: Layout.horizontal(terminal, terminal))

    try do
      assert {:ok, subscription, %{view: %{"session_id" => id}}} =
               Events.subscribe_session(client, session.id)

      assert id == session.id
      assert [%{blocks: [first, second]}] = session.initial_windows

      [first, second]
      |> Enum.with_index()
      |> Task.async_stream(
        fn {target, index} ->
          marker = label <> "-#{index}"
          # The complete marker is absent from the typed command and its echo.
          input = "printf '%s%s\\n' '#{label}' '-#{index}'; exit 0"
          assert {:ok, _bytes} = Terminals.write_line(client, target, input)
          assert {:ok, %{"content" => output}} = Terminals.wait_for_output(client, target, marker)
          assert String.contains?(output, marker)
          assert {:ok, %{"exit_code" => 0}} = Terminals.wait_for_exit(client, target)
        end,
        timeout: 8_000
      )
      |> Enum.each(fn {:ok, _result} -> :ok end)

      assert :ok = Events.unsubscribe(client, subscription)
    after
      assert :ok = Sessions.destroy(client, session.id)
    end
  end
end
