defmodule RexEx.Test.ControlServer do
  @moduledoc false

  import ExUnit.Assertions

  @guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
  @timeout 5_000

  def start(scenario) do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(socket_tmp_dir(), "rexex-" <> suffix)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(dir) end)
    path = Path.join(dir, "control socket.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}])

    task =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, @timeout)

        try do
          scenario.(socket)
        after
          :gen_tcp.close(socket)
        end
      end)

    {path, task}
  end

  # Darwin's usual TMPDIR can make the complete pathname too long for AF_UNIX.
  defp socket_tmp_dir do
    if :os.type() == {:unix, :darwin}, do: "/private/tmp", else: System.tmp_dir!()
  end

  def upgrade(socket, protocol \\ "rex.control.v1"),
    do: upgrade(socket, "/api/control", "rex.control.v1", protocol)

  def upgrade_data(socket),
    do: upgrade(socket, "/api/data", "rex.data.terminal.v1", "rex.data.terminal.v1")

  def upgrade_bytes(socket),
    do: upgrade(socket, "/api/data", "rex.data.bytes.v1", "rex.data.bytes.v1")

  defp upgrade(socket, path, requested, protocol) do
    [request | lines] = socket |> read_headers("") |> String.split("\r\n", trim: true)
    assert request == "GET #{path} HTTP/1.1"

    headers =
      Map.new(lines, fn line ->
        [name, value] = String.split(line, ":", parts: 2)
        {String.downcase(name), String.trim(value)}
      end)

    assert headers["host"] == "localhost"
    assert headers["sec-websocket-protocol"] == requested
    refute Map.has_key?(headers, "sec-websocket-extensions")
    accept = :crypto.hash(:sha, headers["sec-websocket-key"] <> @guid) |> Base.encode64()

    :gen_tcp.send(socket, [
      "HTTP/1.1 101 Switching Protocols\r\n",
      "Upgrade: websocket\r\nConnection: Upgrade\r\n",
      "Sec-WebSocket-Accept: ",
      accept,
      "\r\n",
      "Sec-WebSocket-Protocol: ",
      protocol,
      "\r\n\r\n"
    ])
  end

  def assert_hello(socket) do
    {1, hello} = read_frame(socket)
    assert byte_size(hello) < 512

    assert JSON.decode!(hello) == %{
             "type" => "hello",
             "api_revision" => 31,
             "api_min_revision" => 31,
             "client" => %{"kind" => "other", "name" => "RexEx"}
           }
  end

  def assert_version_request(socket) do
    {1, request} = read_frame(socket)

    assert JSON.decode!(request) == %{
             "type" => "request",
             "id" => "1",
             "method" => "server.version"
           }
  end

  def assert_socket_closed(socket) do
    assert :gen_tcp.recv(socket, 1, @timeout) == {:error, :closed}
  end

  def send_json(socket, value), do: :gen_tcp.send(socket, frame(1, JSON.encode!(value)))

  def frame(opcode, payload, fin \\ 1) do
    size = byte_size(payload)

    if size < 126 do
      <<fin::1, 0::3, opcode::4, 0::1, size::7, payload::binary>>
    else
      <<fin::1, 0::3, opcode::4, 0::1, 126::7, size::16, payload::binary>>
    end
  end

  def read_frame(socket) do
    <<1::1, 0::3, opcode::4, 1::1, size::7>> = read_exact(socket, 2)

    size =
      case size do
        126 -> :binary.decode_unsigned(read_exact(socket, 2))
        size when size < 126 -> size
      end

    mask = read_exact(socket, 4)
    masked = read_exact(socket, size)
    key_stream = :binary.copy(mask, div(size + 3, 4))

    {opcode, :crypto.exor(masked, binary_part(key_stream, 0, size))}
  end

  defp read_exact(_socket, 0), do: ""

  defp read_exact(socket, size) do
    {:ok, bytes} = :gen_tcp.recv(socket, size, @timeout)
    bytes
  end

  defp read_headers(socket, acc) do
    if String.ends_with?(acc, "\r\n\r\n"),
      do: acc,
      else: read_headers(socket, acc <> read_exact(socket, 1))
  end
end
