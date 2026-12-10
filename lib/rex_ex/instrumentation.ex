defmodule RexEx.Instrumentation do
  @moduledoc false

  @queue_limit 256

  def available(false), do: :ok

  def available(true) do
    case Application.ensure_all_started(:telemetry) do
      {:ok, _apps} -> :ok
      {:error, _error} -> RexEx.Error.result(:unsupported_capability, :telemetry)
    end
  end

  def start(false), do: nil
  def start(true), do: spawn_link(fn -> loop() end)

  def emit(nil, _event, _measures, _metadata), do: :ok

  def emit(pid, event, measures, metadata) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, depth} when depth < @queue_limit ->
        send(pid, {:event, event, measures, metadata})

      _unavailable ->
        :ok
    end

    :ok
  end

  def stop(nil), do: :ok
  def stop(pid), do: Process.exit(pid, :shutdown)

  def duration(started), do: System.monotonic_time(:microsecond) - started

  defp loop do
    receive do
      {:event, event, measures, metadata} ->
        apply(:telemetry, :execute, [[:rex_ex | event], measures, metadata])
        loop()
    end
  end
end
