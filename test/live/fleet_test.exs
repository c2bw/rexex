defmodule RexEx.Live.FleetTest do
  use ExUnit.Case

  @moduletag :live

  if System.get_env("REXEX_SECOND_SOCKET") do
    alias RexEx.{Error, Fleet, Layout, Sessions, Terminals}

    test "owns two isolated Rex servers and rejects cross-client pane input" do
      fleet = start_supervised!({Fleet, []})

      assert {:ok, first} =
               Fleet.add(fleet, "first",
                 socket: System.fetch_env!("REXEX_SOCKET"),
                 api_revision: 31
               )

      assert {:ok, second} =
               Fleet.add(fleet, "second",
                 socket: System.fetch_env!("REXEX_SECOND_SOCKET"),
                 api_revision: 30
               )

      assert :ok = RexEx.await_ready(first)
      assert :ok = RexEx.await_ready(second)

      assert {:ok,
              %{"first" => {:ok, %{"instance_id" => a}}, "second" => {:ok, %{"instance_id" => b}}}} =
               Fleet.status(fleet)

      assert a != b

      nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      layout = Layout.terminal(shell: "none", command: ["/bin/sh"])

      assert {:ok, session} =
               Sessions.create(first, label: "rexex-fleet-" <> nonce, layout: layout)

      try do
        assert [%{blocks: [target]}] = session.initial_windows

        assert {:error, %Error{kind: :foreign_target}} =
                 Terminals.write(second, target, "fixture")

        assert {:ok, %{}} = Terminals.read(first, target)
      after
        assert :ok = Sessions.destroy(first, session.id)
      end

      assert {:ok, []} = Sessions.list(first)
      assert {:ok, []} = Sessions.list(second)
    end
  end
end
