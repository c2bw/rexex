defmodule RexEx.EndpointTest do
  use ExUnit.Case, async: true

  alias RexEx.{Endpoint, Error}
  alias RexEx.Test.ControlServer

  test "rejects native network schemes, credentials, and ambiguous socket configuration" do
    for value <- [
          "https://build.ts.net",
          "http://127.0.0.1:8000",
          "ssh://account@host",
          "unix://user@host/a.sock",
          "unix:///a.sock?redirect=host"
        ] do
      assert {:error, %Error{kind: :unsupported_endpoint}} = Endpoint.parse(value)
    end

    assert {:ok, unix} = Endpoint.parse("unix:///tmp/a%20space.sock")

    assert {:error, %Error{kind: :invalid_options}} =
             RexEx.start_link(socket: "/tmp/other.sock", endpoint: unix)

    assert {:ok, bridge} = Endpoint.bridge("/tmp/owned.sock", "trusted-host")
    refute inspect(bridge) =~ "trusted-host"
    refute inspect(bridge) =~ "owned.sock"

    assert {:error, %Error{kind: :unsupported_capability}} =
             RexEx.start_link(endpoint: bridge, resume: true)
  end

  test "checks the expected host before allowing an application request" do
    {path, peer} =
      server("owned-host", fn socket ->
        {1, bytes} = ControlServer.read_frame(socket)
        assert %{"method" => "server.version", "id" => id} = JSON.decode!(bytes)
        reply(socket, id, %{"rex_version" => "fixture", "platform" => "linux", "dirty" => false})
        assert {8, <<1000::16>>} = ControlServer.read_frame(socket)
      end)

    assert {:ok, endpoint} = Endpoint.bridge(path, "owned-host")
    client = start_supervised!({RexEx, endpoint: endpoint, api_revision: 31}, restart: :temporary)
    assert :ok = RexEx.await_ready(client)
    assert {:ok, %{"rex_version" => "fixture"}} = RexEx.Server.version(client)

    assert {:ok, target} = RexEx.Target.bind(client, "s", "b")

    assert {:error, %Error{kind: :unsupported_capability, reason: :bridge_data}} =
             RexEx.Terminals.subscribe_stream(client, target)

    assert :ok = RexEx.stop(client)
    Task.await(peer)
  end

  test "fails closed on a different host identity" do
    {path, peer} = server("other-host", &ControlServer.assert_socket_closed/1)
    assert {:ok, endpoint} = Endpoint.bridge(path, "owned-host")
    client = start_supervised!({RexEx, endpoint: endpoint, api_revision: 31})

    assert {:error, %Error{kind: :endpoint_identity, reason: :host_identity_mismatch}} =
             RexEx.await_ready(client)

    assert {:error, %Error{kind: :not_ready, outcome: :not_sent}} =
             RexEx.call(client, "session.create", %{})

    Task.await(peer)
  end

  test "opt-in bridge data: true validates options, verifies host identity, and permits data reservations" do
    assert {:error, %Error{kind: :invalid_options}} =
             Endpoint.bridge("/tmp/owned.sock", "owned-host", data: "yes")

    assert {:error, %Error{kind: :invalid_options}} =
             Endpoint.bridge("/tmp/owned.sock", "owned-host", unknown: true)

    {path, peer} =
      server("owned-host", fn socket ->
        {1, bytes} = ControlServer.read_frame(socket)
        assert %{"method" => "server.version", "id" => id} = JSON.decode!(bytes)
        reply(socket, id, %{"rex_version" => "fixture", "platform" => "linux", "dirty" => false})
        assert {8, <<1000::16>>} = ControlServer.read_frame(socket)
      end)

    assert {:ok, endpoint} = Endpoint.bridge(path, "owned-host", data: true)
    refute inspect(endpoint) =~ "owned-host"
    refute inspect(endpoint) =~ path

    assert {:error, %Error{kind: :unsupported_capability, reason: :bridge_resume}} =
             RexEx.start_link(endpoint: endpoint, resume: true)

    client = start_supervised!({RexEx, endpoint: endpoint, api_revision: 31}, restart: :temporary)
    assert {:ok, %{"rex_version" => "fixture"}} = RexEx.Server.readiness(client, timeout: 2_000)

    # Data reservations are permitted on data: true bridges (returns the verified socket path)
    {:ok, _contract, epoch} =
      RexEx.connection_call(client, :contract, System.monotonic_time(:millisecond) + 5_000)

    assert {:ok, ^path} =
             RexEx.connection_call(
               client,
               {:reserve_download, epoch},
               System.monotonic_time(:millisecond) + 5_000
             )

    assert :ok = RexEx.stop(client)
    Task.await(peer)
  end

  defp server(host_id, scenario) do
    ControlServer.start(fn socket ->
      assert :ok = ControlServer.upgrade(socket)
      ControlServer.assert_hello(socket)

      assert :ok =
               ControlServer.send_json(socket, %{
                 "type" => "welcome",
                 "protocol" => "rex.control.v1",
                 "api_revision" => 31,
                 "limits" => %{"max_message_bytes" => 1_048_576}
               })

      {1, bytes} = ControlServer.read_frame(socket)
      assert %{"method" => "server.status", "id" => id} = JSON.decode!(bytes)
      reply(socket, id, %{"host_id" => host_id, "instance_id" => "instance"})
      scenario.(socket)
    end)
  end

  defp reply(socket, id, payload) do
    assert :ok =
             ControlServer.send_json(socket, %{
               "type" => "response",
               "id" => id,
               "seq" => 0,
               "payload" => payload
             })
  end
end
