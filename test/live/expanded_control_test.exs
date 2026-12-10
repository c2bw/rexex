defmodule RexEx.Live.ExpandedControlTest do
  use ExUnit.Case

  alias RexEx.{Blocks, Clients, Layout, Sessions, Terminals, Windows}

  @moduletag :live

  for revision <- [30, 31] do
    test "exercises the expanded control methods on revision #{revision}" do
      revision = unquote(revision)

      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: revision}
        )

      assert :ok = RexEx.await_ready(client)

      label = "rexex-expanded-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      layout = Layout.terminal(shell: "none", command: ["/bin/sh"])
      assert {:ok, session} = Sessions.create(client, label: label, layout: layout)

      try do
        assert {:ok, %{client_id: id}} = Sessions.attach(client, session.id)
        assert {:ok, %{"clients" => clients}} = Clients.list(client)
        assert Enum.any?(clients, &(&1["client_id"] == id))
        assert {:ok, %{"client" => %{"client_id" => ^id}}} = Clients.inspect(client, id)
        assert {:ok, %{"clients" => attached}} = Sessions.clients(client, session.id)
        assert Enum.any?(attached, &(&1["client_id"] == id))
        assert {:ok, _rev} = Sessions.set_label(client, session.id, label <> "-renamed")

        assert [%{id: window_id, blocks: [first]}] = session.initial_windows
        assert {:ok, _rev} = Windows.set_label(client, session.id, window_id, "fixture")
        assert {:ok, next} = Windows.create(client, session.id, layout)
        assert {:ok, _rev} = Windows.move(client, session.id, next.id, window_id)
        assert {:ok, _rev} = Windows.focus(client, session.id, window_id)
        assert {:ok, %{blocks: [_second]}} = Blocks.split(client, first, :horizontal, layout)
        assert {:ok, _rev} = Blocks.focus_next(client, session.id)
        assert {:ok, _rev} = Blocks.set_label(client, first, "first")
        assert {:ok, %{"blocks" => blocks}} = Sessions.blocks(client, session.id)
        assert Enum.any?(blocks, &(&1["block_id"] == first.block_id and &1["label"] == "first"))

        assert {:ok, %{}} = Terminals.pwd(client, first)
        assert {:ok, %{"title" => _title}} = Terminals.title(client, first)
        assert {:ok, %{"records" => _records}} = Terminals.program_status(client, first)
        assert {:ok, %{"status" => _status}} = Terminals.ports(client, first)
      after
        assert :ok = Sessions.destroy(client, session.id)
      end
    end
  end
end
