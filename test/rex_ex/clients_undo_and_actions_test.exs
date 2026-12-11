defmodule RexEx.ClientsUndoAndActionsTest do
  use ExUnit.Case, async: true

  alias RexEx.{Blocks, Clients, Error, Sessions, Target, Windows}

  test "validates Clients.action/3, perform/4, and reply/3 arguments strictly" do
    assert {:error, %Error{kind: :invalid_options}} = Clients.action(self(), "")

    assert {:error, %Error{kind: :invalid_options}} =
             Clients.action(self(), "demo", origin: "script")

    assert {:error, %Error{kind: :invalid_options}} =
             Clients.action(self(), "demo", block_id: "b1")

    assert {:error, %Error{kind: :invalid_options}} = Clients.perform(self(), "", "demo")
    assert {:error, %Error{kind: :invalid_options}} = Clients.perform(self(), "c1", "")

    assert {:error, %Error{kind: :invalid_options}} =
             Clients.perform(self(), "c1", "demo", timeout_ms: -1)

    assert {:error, %Error{kind: :invalid_options}} = Clients.reply(self(), "", result: nil)
    assert {:error, %Error{kind: :invalid_options}} = Clients.reply(self(), "call-1", [])

    assert {:error, %Error{kind: :invalid_options}} =
             Clients.reply(self(), "call-1",
               result: :ok,
               error: %{code: "refused", message: "no"}
             )

    assert {:error, %Error{kind: :invalid_options}} =
             Clients.reply(self(), "call-1", error: %{code: "", message: "no"})
  end

  test "validates undoable option on Blocks.close/3, Windows.close/4, and Sessions.destroy/3" do
    target = %Target{session_id: "s1", block_id: "b1"}

    assert {:error, %Error{kind: :invalid_options}} =
             Blocks.close(self(), target, undoable: "yes")

    assert {:error, %Error{kind: :invalid_options}} =
             Windows.close(self(), "s1", "w1", undoable: 1)

    assert {:error, %Error{kind: :invalid_options}} =
             Sessions.destroy(self(), "s1", undoable: :yes)
  end

  @tag :live
  test "live Rex 1.0.1 round-trips undoable block close + Clients.undo_close/1 and client.action" do
    socket = System.fetch_env!("REX_EX_LIVE_SOCKET")
    {:ok, client} = RexEx.start_link(socket: socket)

    on_exit(fn ->
      try do
        if Process.alive?(client), do: RexEx.stop(client)
      catch
        :exit, _ -> :ok
      end
    end)

    assert :ok == RexEx.await_ready(client, timeout: 5_000)
    {:ok, %RexEx.Session{id: sid}} = Sessions.create(client, label: "rexex-012-undo")

    try do
      {:ok, %{blocks: [target | _]}} =
        Windows.create(client, sid, RexEx.Layout.terminal())

      block_id = target.block_id

      # Split so we have 2 panes, close the new one with undoable: true, then undo_close
      {:ok, %{blocks: [split_target | _]}} =
        Blocks.split(client, target, :horizontal, RexEx.Layout.terminal())

      split_id = split_target.block_id

      assert {:ok, _rev} = Blocks.close(client, split_target, undoable: true)
      assert {:ok, reopened} = Clients.undo_close(client)
      assert reopened["session_id"] == sid
      assert reopened["block_id"] == split_id

      # Calling undo_close when nothing left returns :not_found server error
      assert {:error, %Error{kind: :server, reason: %{"code" => "not_found"}}} =
               Clients.undo_close(client)

      # Built-in block action via Clients.action/3 (com.superlogical.terminal.reset)
      assert {:ok, _} =
               Clients.action(client, "com.superlogical.terminal.reset",
                 session_id: sid,
                 block_id: block_id,
                 origin: "api"
               )
    after
      _ = Sessions.destroy(client, sid)
    end
  end
end
