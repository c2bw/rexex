defmodule RexEx.ConfigTest do
  use ExUnit.Case, async: false

  alias RexEx.{Config, Error}

  setup do
    previous = System.get_env("REX_SERVER")

    on_exit(fn ->
      if previous,
        do: System.put_env("REX_SERVER", previous),
        else: System.delete_env("REX_SERVER")
    end)
  end

  test "an explicit path wins over the environment, including spaces" do
    System.put_env("REX_SERVER", "wss://rex.example.invalid")

    assert {:ok, %{socket: "/tmp/explicit socket.sock"}} =
             Config.new(socket: "/tmp/explicit socket.sock")
  end

  test "accepts plain paths and decodes local Unix URIs without a fallback" do
    System.put_env("REX_SERVER", "unix:///tmp/a%20space.sock")
    assert {:ok, %{socket: "/tmp/a space.sock"}} = Config.new([])

    System.put_env("REX_SERVER", "/tmp/b space.sock")
    assert {:ok, %{socket: "/tmp/b space.sock"}} = Config.new([])

    System.put_env("REX_SERVER", "unix://server/elsewhere")
    assert {:error, %Error{kind: :unsupported_endpoint}} = Config.new([])
  end

  test "rejects invalid client resource limits and a NUL in a Unix URI" do
    assert {:error, %Error{kind: :invalid_options}} =
             Config.new(socket: "/tmp/test.sock", max_pending: 0)

    System.put_env("REX_SERVER", "unix:///tmp/rex%00.sock")
    assert {:error, %Error{kind: :invalid_socket_path}} = Config.new([])
  end
end
