defmodule RexEx.Live.APICoverageTest do
  use ExUnit.Case

  alias RexEx.{
    Blocks,
    Clients,
    Hosts,
    Layers,
    Layout,
    Server,
    Sessions,
    Target,
    Targets,
    Terminals,
    Windows
  }

  @moduletag :live

  for revision <- [30, 31] do
    test "discovers configured hosts, workspace targets and terminal metadata on #{revision}" do
      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)
      assert {:ok, %{"hosts" => hosts, "hash" => hash}} = Hosts.list(client)
      assert is_list(hosts) and is_binary(hash)
      assert {:ok, creators} = Server.block_creators(client)
      assert Enum.any?(creators, &(&1["name"] == "com.superlogical.terminal"))

      label = "rexex-discovery-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      assert {:ok, session} = Sessions.create(client, label: label, layout: shell())

      try do
        [terminal] = hd(session.initial_windows).blocks

        assert {:ok,
                [
                  %{target: ^terminal, raw: %{"status" => "resolved"}},
                  %{raw: %{"status" => "not_found"}}
                ]} =
                 Targets.resolve(client, [:block], [terminal.block_id, label <> "-missing"])

        assert {:ok, completions} = Targets.complete(client, [:session], label)
        assert Enum.any?(completions, &match?(%{raw: %{"value" => ^label}}, &1))
        assert %Target{block_id: bid} = terminal

        assert {:ok, %{"block_id" => ^bid, "creator_name" => "com.superlogical.terminal"}} =
                 Blocks.describe(client, terminal)

        window_id = hd(session.initial_windows).id

        assert {:ok, [%{raw: %{"target" => %{"window_id" => ^window_id}}}]} =
                 Targets.resolve(client, [:window], [window_id], session: session.id)

        assert {:ok, %{client_id: own_client}} = Sessions.attach(client, session.id)

        assert {:ok, [%{raw: %{"target" => %{"client_id" => ^own_client}}}]} =
                 Targets.resolve(client, [:client], [own_client], session: session.id)

        assert {:ok, %{"rows" => rows, "columns" => columns}} = Terminals.size(client, terminal)
        assert rows > 0 and columns > 0
        assert {:ok, %{"canonical" => canonical}} = Terminals.input_mode(client, terminal)
        assert is_boolean(canonical)
        assert {:ok, [%{"number" => _, "set" => _} | _]} = Terminals.modes(client, terminal)
        assert {:ok, []} = Terminals.program_resume_records(client, terminal)

        assert {:ok, %{"status" => "ok", "entries" => entries}} =
                 Terminals.list_dir(client, terminal, "/")

        assert is_list(entries)
      after
        assert :ok = Sessions.destroy(client, session.id)
      end
    end
  end

  for revision <- [30, 31] do
    test "routes literal paste and physical keys to an owned terminal on #{revision}" do
      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)
      assert {:ok, %{"principal" => %{"transport" => "unix"}}} = Server.whoami(client)
      assert :ok = Clients.set_label(client, "rexex-r1-input")
      assert {:ok, %{"bindings" => bindings}} = Clients.keymap(client)
      assert is_list(bindings)

      assert {:ok, session} = Sessions.create(client, layout: shell())

      try do
        [terminal] = hd(session.initial_windows).blocks
        assert {:ok, %{client_id: self_id}} = Sessions.attach(client, session.id)
        assert {:ok, owner} = Blocks.claim(client, terminal, :take)
        assert owner == self_id
        assert :ok = Terminals.request_size(client, terminal, 91, 33)
        assert {:ok, %{"columns" => 91, "rows" => 33}} = Terminals.size(client, terminal)
        assert {:ok, _owner} = Blocks.release(client, terminal)
        assert :ok = Sessions.detach(client, session.id)
        assert :ok = Terminals.reset(client, terminal)
        assert :ok = Terminals.clear(client, terminal)

        assert {:ok, %{"last_exit" => nil}} = Terminals.process_info(client, terminal)
        assert {:ok, 0} = Terminals.write(client, terminal, "")
        assert :ok = Terminals.paste(client, terminal, "printf 'rexex-%s\n' 'paste-proof'")
        assert {:ok, handled} = Clients.key(client, terminal, enter_event())
        assert is_boolean(handled)

        assert {:ok, %{"content" => text}} =
                 Terminals.wait_for_output(client, terminal, "rexex-paste-proof")

        assert String.contains?(text, "rexex-paste-proof")

        assert {:ok, %{"id" => snapshot_id}} =
                 Terminals.read(client, terminal, max_bytes: 32, trim: true)

        assert {:ok, %{"data" => data, "total" => total, "eof" => false}} =
                 Terminals.read_blob(client, terminal, snapshot_id, max_bytes: 32)

        assert byte_size(data) > 0 and total > byte_size(data)
      after
        assert :ok = Sessions.destroy(client, session.id)
      end
    end

    test "moves, focuses and transfers an owned workspace and manipulates layers on #{revision}" do
      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)
      assert {:ok, one} = Sessions.create(client, layout: shell())
      assert {:ok, two} = Sessions.create(client, layout: shell())

      try do
        first_window = hd(one.initial_windows)
        [a] = first_window.blocks
        assert :ok = Sessions.move(client, two.id, one.id)
        assert {:ok, %{blocks: [b]}} = Blocks.split(client, a, :horizontal, shell())
        assert {:ok, _} = Blocks.focus(client, b)
        assert {:ok, _} = Blocks.resize(client, a, b, :horizontal, 0.4)
        assert {:ok, _} = Blocks.focus_direction(client, one.id, :left)
        assert {:ok, _} = Blocks.focus_previous(client, one.id)
        assert {:ok, %{zoomed: true}} = Blocks.zoom(client, a, true)
        assert {:ok, %{zoomed: false}} = Blocks.zoom(client, a, false)
        assert {:ok, _} = Blocks.swap(client, a, b)
        assert {:ok, _} = Blocks.detach(client, b)
        assert {:ok, %{"created_split_id" => _}} = Blocks.move(client, b, a, direction: :vertical)

        {x, y, w, h} = bounds = {0.1, 0.1, 0.5, 0.5}
        assert {:ok, %{id: float}} = Layers.float(client, b, bounds)

        assert {:ok, %{id: overlay, blocks: [%Target{scope: {^client, _}}]}} =
                 Layers.create(client, one.id, {x, y, w + 0.1, h}, shell(),
                   window_id: first_window.id
                 )

        assert {:ok, _} = Layers.raise_layer(client, one.id, float, overlay)
        assert {:ok, _} = Layers.lower_layer(client, one.id, float, overlay)
        assert {:ok, _} = Layers.resize(client, one.id, overlay, bounds)
        assert {:ok, _} = Layers.set_state(client, one.id, overlay, :minimized)
        assert {:ok, _} = Layers.set_state(client, one.id, overlay, :normal, focus: true)
        assert {:ok, _} = Layers.close(client, one.id, overlay)

        assert {:ok, second_window} = Windows.create(client, one.id, shell())
        assert {:ok, _} = Windows.cycle(client, one.id, :previous)
        assert {:ok, _} = Windows.cycle(client, one.id, :next)

        assert {:ok, %{source_revision: _, destination_revision: _}} =
                 Windows.transfer(client, one.id, second_window.id, two.id)

        assert {:ok, %{"windows" => windows}} = Sessions.view(client, two.id)
        assert Enum.any?(windows, &(&1["window_id"] == second_window.id))
        assert {:ok, _} = Windows.close(client, two.id, second_window.id)
      after
        assert :ok = Sessions.destroy(client, one.id)
        assert :ok = Sessions.destroy(client, two.id)
      end
    end
  end

  defp enter_event do
    %{
      "key" => "enter",
      "action" => "press",
      "mods" => "",
      "consumed_mods" => "",
      "text" => "",
      "unshifted_codepoint" => 0,
      "composing" => false
    }
  end

  defp shell, do: Layout.terminal(shell: "none", command: ["/bin/sh"])
end
