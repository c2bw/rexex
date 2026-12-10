defmodule RexEx.Live.WorkspaceTest do
  use ExUnit.Case

  alias RexEx.{Blocks, Layout, Server, Sessions, Terminals, Windows}

  @moduletag :live

  test "creates, splits, reads, and destroys an owned Rex workspace" do
    client = start_supervised!({RexEx, socket: System.fetch_env!("REXEX_SOCKET")})
    assert :ok = RexEx.await_ready(client)
    assert {:ok, %{"api_revision" => revision}} = Server.version(client)
    assert revision >= 31

    nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    label = "rexex-workspace-" <> nonce
    layout = Layout.terminal(shell: "none", command: ["/bin/sh"])

    assert {:ok, session} = Sessions.create(client, label: label, layout: layout)

    try do
      assert {:ok, sessions} = Sessions.list(client)
      assert Enum.any?(sessions, &(&1["session_id"] == session.id))
      assert {:ok, %{view: %{"session_id" => id}}} = Sessions.attach(client, session.id)
      assert id == session.id

      assert [%{id: window_id, blocks: [first]}] = session.initial_windows
      assert {:ok, %{blocks: [second]}} = Blocks.split(client, first, :horizontal, layout)
      assert {:ok, _rev} = Blocks.resize(client, first, second, :horizontal, 0.4)
      assert {:ok, _rev} = Blocks.focus(client, second)
      assert {:ok, _rev} = Windows.focus(client, session.id, window_id)

      assert {:ok, window} = Windows.create(client, session.id, layout)
      assert {:ok, _rev} = Windows.close(client, session.id, window.id)

      assert {:ok, _bytes} =
               Terminals.write_line(client, second, "printf '%s%s\\n' 'rexex-' '#{nonce}'")

      assert {:ok, %{"content" => content}} =
               await_output(client, second, "rexex-" <> nonce, 3_000)

      assert String.contains?(content, "rexex-" <> nonce)
      assert {:ok, %{"last_exit" => nil}} = Terminals.process_info(client, second)
      assert {:ok, _rev} = Blocks.close(client, second)

      assert {:ok, %{"session_id" => ^id, "windows" => [%{"window_id" => ^window_id}]}} =
               Sessions.view(client, id)
    after
      assert :ok = Sessions.destroy(client, session.id)
    end
  end

  defp await_output(client, target, marker, timeout) do
    fetch_until(client, target, marker, System.monotonic_time(:millisecond) + timeout)
  end

  defp fetch_until(client, target, marker, deadline) do
    with {:ok, %{"content" => content} = snapshot} <- Terminals.read(client, target, trim: true) do
      cond do
        String.contains?(content, marker) ->
          {:ok, snapshot}

        System.monotonic_time(:millisecond) >= deadline ->
          {:error, :timeout}

        true ->
          Process.sleep(25)
          fetch_until(client, target, marker, deadline)
      end
    end
  end
end
