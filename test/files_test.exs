defmodule RexEx.FilesTest do
  use ExUnit.Case, async: true

  alias RexEx.{Destination, Error, Files, Target}
  alias RexEx.Test.{ControlServer, FakeTransport}

  setup do
    dir =
      Path.join(
        if(:os.type() == {:unix, :darwin}, do: "/private/tmp", else: "/tmp"),
        "rexex-file-test-" <> Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
      )

    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir}
  end

  @tag :linux_downloads
  test "rejects symlinks, writable parents and an existing destination", %{dir: dir} do
    existing = Path.join(dir, "existing")
    File.write!(existing, "original")
    assert {:error, %Error{kind: :destination_exists}} = Destination.validate(existing)

    link = Path.join(dir, "symlink")
    File.ln_s!(dir, link)

    assert {:error, %Error{kind: :unsafe_destination}} =
             Destination.validate(Path.join(link, "file"))

    File.chmod!(dir, 0o777)

    assert {:error, %Error{kind: :unsafe_destination}} =
             Destination.validate(Path.join(dir, "file"))

    assert File.read!(existing) == "original"
  end

  test "atomic publish preserves a destination created during transfer", %{dir: dir} do
    destination = Path.join(dir, "final")

    result =
      Destination.stage(
        destination,
        fn io ->
          :ok = :file.write(io, "download")
          File.write!(destination, "concurrent")
          {:ok, :data}
        end,
        fn -> :ok end
      )

    assert {:error, %Error{kind: :destination_exists}} = result
    assert File.read!(destination) == "concurrent"
    assert File.ls!(dir) == ["final"]
  end

  test "stages no partial file after a disk-full result", %{dir: dir} do
    destination = Path.join(dir, "full")

    result =
      Destination.stage(
        destination,
        fn io ->
          :ok = :file.write(io, "prefix")
          Error.result(:destination_failed, :enospc)
        end,
        fn -> :ok end
      )

    assert {:error, %Error{kind: :destination_failed, reason: :enospc}} = result
    assert File.ls!(dir) == []
  end

  @tag :linux_downloads
  test "partial native data closure never publishes a file", %{dir: dir} do
    {path, peer} =
      data_peer(fn socket ->
        :gen_tcp.send(socket, ControlServer.frame(2, "truncated"))
      end)

    {client, conn, wire} = client(path)
    destination = Path.join(dir, "result")
    task = Task.async(fn -> Files.download(client, target(), "/fixture/source", destination) end)
    ticket(conn, wire, 20)
    assert {:error, %Error{kind: :incomplete_transfer}} = Task.await(task)
    Task.await(peer)
    assert File.ls!(dir) == []
  end

  @tag :linux_downloads
  test "caller cancellation clears staging and the transfer slot", %{dir: dir} do
    parent = self()

    {path, peer} =
      data_peer(fn socket ->
        send(parent, :stream_open)
        ControlServer.assert_socket_closed(socket)
      end)

    {client, conn, wire} = client(path)

    owner =
      spawn(fn ->
        Files.download(client, target(), "/fixture/source", Path.join(dir, "result"))
      end)

    ticket(conn, wire, 20)
    assert_receive :stream_open, 2_000
    [worker] = Map.values(:sys.get_state(conn).downloads)
    monitor = Process.monitor(worker)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}, 4_000
    Task.await(peer)
    assert {:ok, %{downloads: 0}} = RexEx.stats(client)
    assert File.ls!(dir) == []
  end

  @tag :linux_downloads
  test "caller death during attachment never requests a file ticket", %{dir: dir} do
    {client, conn, wire} =
      client("/fake/download-" <> Integer.to_string(System.unique_integer([:positive])))

    {owner, monitor} =
      spawn_monitor(fn ->
        Files.download(client, target(), "/fixture/source", Path.join(dir, "result"))
      end)

    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => attach}}, 1_000
    [worker] = Map.values(:sys.get_state(conn).downloads)
    worker_monitor = Process.monitor(worker)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^owner, :killed}

    reply(conn, wire, attach, %{
      "client_id" => "c",
      "view" => %{"session_id" => "s", "revision" => 1}
    })

    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :normal}
    refute_receive {:request, ^wire, %{"method" => "com.superlogical.terminal.download_begin"}}
    assert {:ok, %{downloads: 0}} = RexEx.stats(client)
    assert File.ls!(dir) == []
  end

  defp data_peer(fun) do
    ControlServer.start(fn socket ->
      :ok = ControlServer.upgrade_bytes(socket)
      assert {2, <<1, 0::128>>} = ControlServer.read_frame(socket)

      :ok =
        :gen_tcp.send(
          socket,
          ControlServer.frame(2, <<0x81, 0::128, 0::24, 0::32, 1::little-64>>)
        )

      fun.(socket)
    end)
  end

  defp client(path) do
    client =
      start_supervised!(
        {RexEx,
         socket: FakeTransport.register(path), transport: FakeTransport, scope_targets: false}
      )

    assert_receive {:dial, dial}
    send(dial, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end

  defp target, do: %Target{session_id: "s", block_id: "b"}

  defp ticket(conn, wire, size) do
    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => attach}}, 1_000

    reply(conn, wire, attach, %{
      "client_id" => "c",
      "view" => %{"session_id" => "s", "revision" => 1}
    })

    assert_receive {:request, ^wire,
                    %{
                      "method" => "com.superlogical.terminal.download_begin",
                      "id" => id,
                      "payload" => payload
                    }}

    assert %{
             "session_id" => "s",
             "block_id" => "b",
             "args" => %{"path" => "/fixture/source", "ref" => "download:" <> _}
           } = payload

    reply(conn, wire, id, %{
      "ticket" => Base.url_encode64(<<0::128>>, padding: false),
      "size" => size,
      "expires_in_ms" => 60_000
    })
  end

  defp reply(conn, wire, id, payload) do
    send(
      conn,
      {:receive, wire, [%{"type" => "response", "id" => id, "seq" => 0, "payload" => payload}]}
    )
  end
end
