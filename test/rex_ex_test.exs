defmodule RexExTest do
  use ExUnit.Case, async: true

  alias RexEx.Test.ControlServer, as: Server

  @external_resource Path.join(__DIR__, "fixtures/revision_31.json")
  %{"welcome" => welcome, "version" => version} =
    @external_resource |> File.read!() |> JSON.decode!()

  @welcome welcome
  @version version

  test "upgrades a Unix socket with spaces, handles fragmentation and ping, and closes normally" do
    {path, task} =
      ready_server(fn socket ->
        assert :ok = Server.send_json(socket, %{"type" => "future_message"})
        assert :ok = Server.send_json(socket, put_in(@version["id"], "someone-else"))

        json = JSON.encode!(@version)
        <<first::binary-size(20), rest::binary>> = json

        assert :ok =
                 :gen_tcp.send(socket, [
                   Server.frame(1, first, 0),
                   Server.frame(9, "probe"),
                   Server.frame(0, rest)
                 ])

        assert {10, "probe"} = Server.read_frame(socket)
        assert {8, <<1000::16>>} = Server.read_frame(socket)
        Server.assert_socket_closed(socket)
      end)

    assert RexEx.server_version(path) == {:ok, @version["payload"]}
    Task.await(task)
  end

  test "rejects a different HTTP subprotocol before sending hello" do
    {path, task} =
      Server.start(fn socket ->
        assert :ok = Server.upgrade(socket, "wrong.protocol")
        Server.assert_socket_closed(socket)
      end)

    assert RexEx.server_version(path) == {:error, {:upgrade, :wrong_subprotocol}}
    Task.await(task)
  end

  test "rejects an unsupported welcome revision before sending an RPC" do
    {path, task} =
      Server.start(fn socket ->
        assert :ok = Server.upgrade(socket)
        Server.assert_hello(socket)
        assert :ok = Server.send_json(socket, put_in(@welcome["api_revision"], 30))
        Server.assert_socket_closed(socket)
      end)

    assert RexEx.server_version(path) == {:error, {:handshake, {:unsupported_revision, 30}}}
    Task.await(task)
  end

  test "rejects a welcome with a malformed message limit" do
    {path, task} =
      Server.start(fn socket ->
        assert :ok = Server.upgrade(socket)
        Server.assert_hello(socket)
        assert :ok = Server.send_json(socket, put_in(@welcome["limits"]["max_message_bytes"], 0))
        Server.assert_socket_closed(socket)
      end)

    assert RexEx.server_version(path) == {:error, {:handshake, :invalid_welcome}}
    Task.await(task)
  end

  test "times out when the server withholds its welcome" do
    {path, task} =
      Server.start(fn socket ->
        assert :ok = Server.upgrade(socket)
        Server.assert_hello(socket)
        Server.assert_socket_closed(socket)
      end)

    assert RexEx.server_version(path, timeout: 500) == {:error, {:handshake, :timeout}}
    Task.await(task)
  end

  test "reports and acknowledges a server close during the handshake" do
    {path, task} =
      Server.start(fn socket ->
        assert :ok = Server.upgrade(socket)
        Server.assert_hello(socket)
        close = <<1008::16, "no common API revision: update client">>
        assert :ok = :gen_tcp.send(socket, Server.frame(8, close))
        assert {8, ^close} = Server.read_frame(socket)
        Server.assert_socket_closed(socket)
      end)

    assert RexEx.server_version(path) == {:error, {:handshake, {:websocket_closed, 1008}}}
    Task.await(task)
  end

  test "reports malformed response JSON" do
    {path, task} =
      ready_server(fn socket ->
        assert :ok = :gen_tcp.send(socket, Server.frame(1, "{"))
        Server.assert_socket_closed(socket)
      end)

    assert RexEx.server_version(path) == {:error, {:rpc, :invalid_json_object}}
    Task.await(task)
  end

  test "closes without replaying the request when its response times out" do
    {path, task} = ready_server(&Server.assert_socket_closed/1)

    assert RexEx.server_version(path, timeout: 500) == {:error, {:rpc, :timeout}}
    Task.await(task)
  end

  test "preserves the server's error envelope" do
    error = %{"code" => "internal", "message" => "fixture failure", "status" => 500}

    {path, task} =
      ready_server(fn socket ->
        response = @version |> Map.delete("payload") |> Map.put("error", error)
        assert :ok = Server.send_json(socket, response)
        assert {8, <<1000::16>>} = Server.read_frame(socket)
        Server.assert_socket_closed(socket)
      end)

    assert RexEx.server_version(path) == {:error, {:rpc, {:server_error, error}}}
    Task.await(task)
  end

  test "rejects a response exceeding the negotiated message limit" do
    {path, task} =
      ready_server(
        fn socket ->
          assert :ok = :gen_tcp.send(socket, Server.frame(1, String.duplicate("x", 65_535), 0))
          assert :ok = :gen_tcp.send(socket, Server.frame(0, "xx"))
          Server.assert_socket_closed(socket)
        end,
        put_in(@welcome["limits"]["max_message_bytes"], 65_536)
      )

    assert RexEx.server_version(path) == {:error, {:rpc, :message_limit_exceeded}}
    Task.await(task)
  end

  test "rejects invalid local paths and timeout values" do
    assert RexEx.server_version("unix:///tmp/rex.sock") ==
             {:error, {:options, :invalid_socket_path}}

    assert RexEx.server_version("/tmp/rex.sock", timeout: 0) ==
             {:error, {:options, :invalid_options}}
  end

  defp ready_server(scenario, welcome \\ @welcome) do
    Server.start(fn socket ->
      assert :ok = Server.upgrade(socket)
      Server.assert_hello(socket)
      assert :ok = Server.send_json(socket, welcome)
      Server.assert_version_request(socket)
      scenario.(socket)
    end)
  end
end
