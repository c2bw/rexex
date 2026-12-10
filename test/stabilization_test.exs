defmodule RexEx.StabilizationTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Protocol}
  alias RexEx.Schema.Validator
  alias RexEx.Test.ControlServer

  test "stopping a negotiating client closes its Unix socket and stops the dial worker" do
    parent = self()

    {path, peer} =
      ControlServer.start(fn socket ->
        assert :ok = ControlServer.upgrade(socket)
        ControlServer.assert_hello(socket)
        send(parent, :hello_seen)
        ControlServer.assert_socket_closed(socket)
      end)

    client = start_supervised!({RexEx, socket: path, api_revision: 31}, restart: :temporary)
    assert_receive :hello_seen, 1_000
    [{control, _admission}] = Registry.lookup(RexEx.ConnectionRegistry, client)
    %{dial: {dial, _monitor}} = :sys.get_state(control)
    monitor = Process.monitor(dial)
    assert :ok = RexEx.stop(client)
    assert_receive {:DOWN, ^monitor, :process, ^dial, :killed}
    Task.await(peer)
  end

  for fault <- [:oversized_message, :unfinished_message, :invalid_frame, :invalid_json] do
    @tag fault: fault
    test "bounds or rejects #{fault} after negotiation", %{fault: fault} do
      {path, peer} =
        ControlServer.start(fn socket ->
          assert :ok = ControlServer.upgrade(socket)
          ControlServer.assert_hello(socket)

          assert :ok =
                   ControlServer.send_json(socket, %{
                     "type" => "welcome",
                     "protocol" => "rex.control.v1",
                     "api_revision" => 31,
                     "limits" => %{"max_message_bytes" => 65_536}
                   })

          ControlServer.assert_version_request(socket)
          inject(socket, fault)
          assert_fault_disconnect(socket, fault)
        end)

      client = start_supervised!({RexEx, socket: path, api_revision: 31})
      assert :ok = RexEx.await_ready(client)

      assert {:error, %Error{kind: :disconnected, reason: reason, outcome: :outcome_unknown}} =
               RexEx.Server.version(client)

      expected =
        case fault do
          :invalid_frame -> :invalid_websocket_frame
          :invalid_json -> :invalid_json_object
          _limit -> :message_limit_exceeded
        end

      assert reason == expected

      Task.await(peer)
    end
  end

  test "request JSON round-trips arbitrary valid UTF-8 and numeric payloads" do
    :rand.seed(:exsss, {31, 30, 101})

    for n <- 1..160 do
      unicode = for _ <- 1..:rand.uniform(20), into: "", do: <<:rand.uniform(0xD7FF) - 1::utf8>>
      payload = %{"text" => unicode, "values" => [nil, true, false, n, -n, n / 7]}
      id = Integer.to_string(n)

      assert {:ok, json} = Protocol.request(id, "fixture", payload)

      assert JSON.decode!(json) == %{
               "id" => id,
               "type" => "request",
               "method" => "fixture",
               "payload" => payload
             }
    end
  end

  test "schema validation reports the exact offending array index throughout a range of sizes" do
    schema = %{
      "type" => "object",
      "required" => ["items"],
      "additionalProperties" => false,
      "properties" => %{"items" => %{"type" => "array", "items" => %{"type" => "integer"}}}
    }

    for size <- 1..30, index <- 0..(size - 1) do
      values = Enum.to_list(1..size)
      assert :ok = Validator.validate(schema, %{"items" => values})

      assert {:error, %Error{kind: :invalid_payload, reason: %{path: ["items", ^index]}}} =
               Validator.validate(schema, %{"items" => List.replace_at(values, index, "wrong")})
    end
  end

  defp assert_fault_disconnect(socket, :unfinished_message) do
    # The client aborts with unread frame bytes. The socket may close before
    # the peer can read the best-effort close frame.
    case :gen_tcp.recv(socket, 8, 5_000) do
      {:ok, <<0x88, 0x82, mask::binary-size(2), _::16, payload::binary-size(2)>>} ->
        assert :crypto.exor(mask, payload) == <<1000::16>>
        assert :gen_tcp.recv(socket, 1, 5_000) in [{:error, :closed}, {:error, :econnreset}]

      result ->
        assert result in [{:error, :closed}, {:error, :econnreset}]
    end
  end

  defp assert_fault_disconnect(socket, _fault) do
    assert {8, <<1000::16>>} = ControlServer.read_frame(socket)
  end

  defp inject(socket, :invalid_json) do
    :gen_tcp.send(socket, ControlServer.frame(1, "[1,2,3]"))
  end

  defp inject(socket, :invalid_frame) do
    :gen_tcp.send(socket, ControlServer.frame(15, "invalid"))
  end

  defp inject(socket, :oversized_message) do
    :gen_tcp.send(socket, [
      ControlServer.frame(1, String.duplicate("x", 35_000), 0),
      ControlServer.frame(0, String.duplicate("x", 35_000))
    ])
  end

  defp inject(socket, :unfinished_message) do
    # Declares a single large frame without finishing it. The decoder must
    # never retain the advertised amount before applying the receive budget.
    :gen_tcp.send(socket, [<<0x81, 127, 3_145_728::64>>, :binary.copy("x", 2_097_152)])
  end
end
