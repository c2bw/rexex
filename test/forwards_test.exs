defmodule RexEx.ForwardsTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Forwards}

  test "rejects public listening, public destinations and reverse direction before any RPC" do
    opts = [session_id: "s", destination: {"127.0.0.1", 5001}]

    for invalid <- [
          [listen: {"0.0.0.0", 0}],
          [destination: {"192.0.2.1", 5001}],
          [destination: {"localhost", 5001}],
          [direction: :remote],
          [max_connections: 33]
        ] do
      assert {:error, %Error{kind: :invalid_forward_options, outcome: :not_sent}} =
               Forwards.open(self(), Keyword.merge(opts, invalid))
    end
  end

  test "a timed-out creation closes the listener and reconciles only its own block" do
    {client, conn, wire} = connected()
    parent = self()

    spawn(fn ->
      result =
        Forwards.open(client, session_id: "s", destination: {"127.0.0.1", 5001}, timeout: 1_000)

      send(parent, {:open_result, result})

      receive do
        {:rex_ex_forward_setup, _label, _result} = cleanup -> send(parent, cleanup)
      after
        2_000 -> :ok
      end
    end)

    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => aid}}, 1_000

    reply(conn, wire, aid, %{
      "client_id" => "c",
      "view" => %{"session_id" => "s", "revision" => 1}
    })

    assert_receive {:request, ^wire,
                    %{"method" => "session.new_block", "payload" => payload, "id" => create}},
                   1_000

    %{"label" => label, "idempotency_key" => idempotency, "options" => options} = payload
    assert label == idempotency
    <<"127.0.0.1:", number::binary>> = options["client_address"]
    port = String.to_integer(number)

    assert_receive {:open_result,
                    {:error,
                     %Error{
                       kind: :timeout,
                       outcome: :outcome_unknown,
                       reason: %{label: ^label, session_id: "s"}
                     }}},
                   2_000

    assert_receive {:request, ^wire, %{"method" => "session.list_blocks", "id" => list}}, 1_000

    assert {:error, :econnrefused} =
             :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 500)

    reply(conn, wire, create, %{"block_id" => "owned"})

    reply(conn, wire, list, %{
      "blocks" => [
        %{
          "label" => label,
          "creator_name" => "com.superlogical.terminal",
          "block_id" => "foreign"
        },
        %{"label" => label, "creator_name" => "com.superlogical.tunnel", "block_id" => "owned"}
      ]
    })

    assert_receive {:request, ^wire,
                    %{
                      "method" => "block.close",
                      "payload" => %{"block_id" => "owned"},
                      "id" => close
                    }},
                   500

    reply(conn, wire, close, %{})
    assert_receive {:rex_ex_forward_setup, ^label, :ok}, 1_000
    refute_receive {:request, ^wire, _}
  end

  test "a setup expiring during attachment never sends block creation" do
    {client, _conn, wire} = connected()

    task =
      Task.async(fn ->
        Forwards.open(client, session_id: "s", destination: {"127.0.0.1", 5001}, timeout: 350)
      end)

    assert_receive {:request, ^wire, %{"method" => "session.attach"}}, 300
    assert {:error, %Error{kind: :timeout, outcome: :not_sent}} = Task.await(task)
    refute_receive {:request, ^wire, %{"method" => "session.new_block"}}
  end

  defp connected do
    alias RexEx.Test.FakeTransport
    client = start_supervised!({RexEx, socket: FakeTransport.path(), transport: FakeTransport})
    assert_receive {:dial, dial}
    send(dial, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end

  defp reply(conn, wire, id, payload) do
    message = %{"type" => "response", "id" => id, "seq" => 0, "payload" => payload}
    send(conn, {:receive, wire, [message]})
  end
end
