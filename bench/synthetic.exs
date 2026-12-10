Code.require_file("../test/support/fake_transport_helper.exs", __DIR__)

defmodule RexEx.Bench do
  alias RexEx.Subscriptions
  alias RexEx.Test.FakeTransport

  def run do
    parent = self()

    peer =
      spawn_link(fn ->
        send(parent, {:socket, FakeTransport.path()})
        peer(nil, nil, 0)
      end)

    socket =
      receive do
        {:socket, socket} -> socket
      end

    {:ok, client} =
      RexEx.start_link(
        socket: socket,
        transport: FakeTransport,
        reconnect_min: 5,
        reconnect_max: 10
      )

    try do
      :ok = RexEx.await_ready(client)
      rpc = Enum.map([1, 10, 100], &rpc_run(client, peer, &1))

      reconnect =
        Enum.map(1..10, fn _ ->
          send(peer, {:interrupt, parent})

          receive do
            :redialed -> :ok
          after
            1_000 -> raise "benchmark peer did not reconnect"
          end

          :ok = RexEx.await_ready(client)
        end)

      {:ok, stats} = RexEx.stats(client)
      true = stats.pending == 0

      %{
        runtime: %{
          elixir: System.version(),
          otp: System.otp_release(),
          schedulers: System.schedulers_online(),
          arch: to_string(:erlang.system_info(:system_architecture))
        },
        rpc: rpc,
        reconnects: length(reconnect),
        terminal_delivery: delivery(),
        process_count: :erlang.system_info(:process_count),
        memory_bytes: :erlang.memory(:total)
      }
    after
      RexEx.stop(client)
      send(peer, :stop)
    end
  end

  defp rpc_run(client, peer, concurrency) do
    start = System.monotonic_time(:microsecond)

    latencies =
      1..1_000
      |> Task.async_stream(
        fn _ ->
          sent = System.monotonic_time(:microsecond)
          {:ok, %{"value" => 1}} = RexEx.call(client, "server.version")
          System.monotonic_time(:microsecond) - sent
        end,
        max_concurrency: concurrency,
        ordered: false
      )
      |> Enum.map(fn {:ok, value} -> value end)
      |> Enum.sort()

    duration = max(System.monotonic_time(:microsecond) - start, 1)
    send(peer, {:max_queue, self()})

    depth =
      receive do
        {:max_queue, depth} -> depth
      end

    %{
      concurrency: concurrency,
      rpcs_per_second: div(1_000_000_000, duration),
      p50_us: Enum.at(latencies, 499),
      p95_us: Enum.at(latencies, 949),
      sampled_control_mailbox_peak: depth
    }
  end

  defp peer(conn, wire, peak) do
    receive do
      {:dial, dial} ->
        send(dial, {:open, :ok})
        peer(conn, wire, peak)

      {:activated, conn, wire} ->
        peer(conn, wire, peak)

      {:request, ^wire, %{"id" => id}} ->
        {:message_queue_len, depth} = Process.info(conn, :message_queue_len)

        send(
          conn,
          {:receive, wire,
           [%{"type" => "response", "id" => id, "seq" => 0, "payload" => %{"value" => 1}}]}
        )

        peer(conn, wire, max(peak, depth))

      {:max_queue, caller} ->
        send(caller, {:max_queue, peak})
        peer(conn, wire, 0)

      {:interrupt, caller} ->
        send(conn, {:drop, wire})

        receive do
          {:closed, ^wire} -> :ok
        end

        receive do
          {:dial, dial} -> send(dial, {:open, :ok})
        end

        receive do
          {:activated, new_conn, new_wire} ->
            send(caller, :redialed)
            peer(new_conn, new_wire, peak)
        end

      :stop ->
        :ok
    end
  end

  defp delivery do
    start = System.monotonic_time(:microsecond)
    bytes = :binary.copy(<<0, 0xC3, 0xA9, 27>>, 16_384)
    <<first::binary-size(12_002), second::binary>> = bytes
    bytes_per_stream = byte_size(bytes)

    for _ <- 1..4 do
      {:ok, fast, subs} = Subscriptions.subscribe(%{}, self(), :terminal_bytes, 1, 1, false)
      {:ok, slow, subs} = Subscriptions.subscribe(subs, self(), :terminal_bytes, 1, 1, false)

      subs =
        Enum.reduce(1..250, subs, fn index, subs ->
          chunk = if rem(index, 2) == 1, do: first, else: second
          subs = Subscriptions.deliver_bytes(subs, chunk)

          receive do
            {:rex_ex, ^fast, {:data, ^chunk}} -> :ok
          end

          {:ok, subs} = Subscriptions.ack(subs, self(), fast, 1)
          subs
        end)

      receive do
        {:rex_ex, ^slow, {:error, %RexEx.Error{reason: :overflow}}} -> :ok
      end

      receive do
        {:rex_ex, ^slow, {:data, _}} -> :ok
      end

      true = map_size(Subscriptions.unsubscribe(subs, self(), fast)) == 0
    end

    %{
      logical_streams: 4,
      chunk_sizes: [byte_size(first), bytes_per_stream - byte_size(first)],
      chunks: 1_000,
      elapsed_us: System.monotonic_time(:microsecond) - start,
      slow_consumers_evicted: 4
    }
  end
end

RexEx.Bench.run() |> JSON.encode!() |> IO.puts()
