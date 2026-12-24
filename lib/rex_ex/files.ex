defmodule RexEx.Files do
  @moduledoc "Bounded native single-file downloads to Linux via an attached Rex terminal."

  alias RexEx.{Control, Destination, Domain, Error, Protocol, Target}

  @idle_limit 2_000

  @typedoc "The number of published bytes and SHA-256 observed by the SDK."
  @type download :: %{bytes: non_neg_integer(), sha256: String.t()}

  @doc """
  Downloads one absolute file path on the Rex machine to one absolute local
  destination. The named terminal must belong to the supplied client. This
  operation publishes only after verified framing, byte count and optional digest.

  The destination must be absent and reside in an existing trusted directory.
  Options are `:max_bytes` (64 MiB by default), `:timeout` (60,000 ms total),
  optional hexadecimal `:sha256`, and `:progress`, a process that receives
  best-effort `{:rex_ex_download, received_bytes, advertised_bytes}` samples.
  `:overwrite` can only be false. A transfer that receives no data for two
  seconds returns `:timeout` even if the total budget remains. Killing the calling process cancels the
  download within the current bounded setup or data read window.
  """
  @spec download(RexEx.client(), Target.t(), binary(), binary(), keyword()) ::
          {:ok, download()} | {:error, Error.t()}
  def download(client, target, source, destination, opts \\ [])

  def download(
        client,
        %Target{session_id: sid, block_id: bid} = target,
        source,
        destination,
        opts
      )
      when is_binary(sid) and sid != "" and is_binary(bid) and bid != "" do
    entered = RexEx.Request.now()

    with {:ok, settings} <- settings(opts),
         deadline = entered + settings.timeout,
         :ok <- Destination.path?(source),
         :ok <- Destination.validate(destination),
         {:ok, [epoch: epoch, deadline: ^deadline]} <- Target.options(client, target, deadline) do
      parent = self()
      request = make_ref()

      {pid, monitor} =
        spawn_monitor(fn ->
          caller = Process.monitor(parent)

          spec = %{
            client: client,
            target: target,
            source: source,
            destination: destination,
            settings: settings,
            caller: caller,
            owner: parent,
            epoch: epoch,
            deadline: deadline
          }

          send(parent, {request, transfer(spec)})
        end)

      receive do
        {^request, result} ->
          Process.demonitor(monitor, [:flush])
          result

        {:DOWN, ^monitor, :process, ^pid, _reason} ->
          Error.result(:transfer_failed)
      end
    end
  end

  def download(_client, _target, _source, _destination, _opts), do: Error.result(:invalid_target)

  defp transfer(spec) do
    with :ok <- Destination.validate(spec.destination),
         {:ok, socket} <-
           RexEx.connection_call(spec.client, {:reserve_download, spec.epoch}, spec.deadline) do
      Destination.stage(spec.destination, fn io -> fetch(spec, socket, io) end, fn ->
        active(spec)
      end)
    end
  end

  defp fetch(spec, socket, io) do
    args = %{"path" => spec.source, "ref" => Protocol.stream_ref("download:")}
    params = %{"block_id" => spec.target.block_id, "args" => args}

    with :ok <- active(spec),
         {:ok, %{"ticket" => ticket, "size" => size, "expires_in_ms" => ttl}}
         when is_binary(ticket) and is_integer(size) and size >= 0 and is_integer(ttl) and ttl > 0 <-
           Domain.attached(
             spec.client,
             spec.target.session_id,
             "com.superlogical.terminal.download_begin",
             params,
             epoch: spec.epoch,
             deadline: spec.deadline,
             authorization: RexEx.Request.ticket(spec.owner)
           ),
         {:ok, <<_::128>> = token} <- Base.url_decode64(ticket, padding: false),
         timeout when timeout > 0 <- min(ttl, spec.deadline - System.monotonic_time(:millisecond)),
         {:ok, control, _metadata} <- Control.open_bytes(socket, min(timeout, 5_000), token) do
      try do
        state = %{
          spec: spec,
          io: io,
          expected_size: size,
          bytes: 0,
          hash: :crypto.hash_init(:sha256)
        }

        with :ok <- size_limit(size, spec.settings.max_bytes), do: receive_data(control, state)
      after
        Control.discard(control)
      end
    else
      {:error, %Error{}} = error -> error
      {:error, _detail} -> Error.result(:transfer_failed, :data_handshake)
      timeout when is_integer(timeout) -> Error.result(:timeout)
      _invalid -> Error.result(:incompatible_schema, :download_ticket, :server_replied)
    end
  end

  defp receive_data(control, state) do
    with :ok <- active(state.spec) do
      deadline = min(state.spec.deadline, System.monotonic_time(:millisecond) + @idle_limit)

      case Control.read_bytes(control, deadline) do
        {:ok, control, ""} ->
          finish(control, state, deadline)

        {:ok, control, bytes} ->
          count = state.bytes + byte_size(bytes)

          with :ok <- size_limit(count, state.spec.settings.max_bytes),
               :ok <- within_advertisement(count, state.expected_size),
               :ok <- :file.write(state.io, bytes) do
            notify(state.spec.settings.progress, count, state.expected_size)

            receive_data(control, %{
              state
              | bytes: count,
                hash: :crypto.hash_update(state.hash, bytes)
            })
          else
            {:error, %Error{}} = error -> error
            {:error, reason} -> Error.result(:destination_failed, reason)
          end

        {:error, :timeout} ->
          Error.result(:timeout)

        {:error, _reason} ->
          Error.result(:incomplete_transfer)
      end
    end
  end

  defp finish(control, state, deadline) do
    actual = state.hash |> :crypto.hash_final() |> Base.encode16(case: :lower)

    with {:error, {:websocket_closed, 1000}} <- Control.read_bytes(control, deadline),
         :ok <- active(state.spec),
         {:ok, %{}, lease} <-
           RexEx.connection_call(state.spec.client, :contract, state.spec.deadline),
         true <- lease == state.spec.epoch,
         true <- state.bytes == state.expected_size,
         true <- is_nil(state.spec.settings.sha256) or state.spec.settings.sha256 == actual do
      {:ok, %{bytes: state.bytes, sha256: actual}}
    else
      false -> Error.result(:integrity_mismatch)
      {:error, %Error{}} = error -> error
      _incomplete -> Error.result(:incomplete_transfer)
    end
  end

  defp active(spec) do
    receive do
      {:DOWN, ref, :process, _pid, _reason} when ref == spec.caller -> Error.result(:cancelled)
    after
      0 ->
        cond do
          not Process.alive?(spec.owner) -> Error.result(:cancelled)
          RexEx.Request.remaining(spec.deadline) == 0 -> Error.result(:timeout)
          true -> :ok
        end
    end
  end

  defp size_limit(value, limit) when value <= limit, do: :ok
  defp size_limit(_value, _limit), do: Error.result(:transfer_size_limit)

  defp within_advertisement(received, advertised) when received <= advertised, do: :ok
  defp within_advertisement(_received, _advertised), do: Error.result(:integrity_mismatch)

  defp notify(nil, _received, _total), do: :ok

  defp notify(pid, received, total) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, depth} when depth < 16 ->
        send(pid, {:rex_ex_download, received, total})

      _unavailable ->
        :ok
    end
  end

  defp settings(opts) do
    fields = %{
      timeout: &(&1 in 1..120_000),
      max_bytes: &(&1 in 0..2_147_483_648),
      sha256: &(is_binary(&1) and Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, &1)),
      progress: &(is_pid(&1) and node(&1) == node()),
      overwrite: &(&1 == false)
    }

    with {:ok, params} <- Domain.params(opts, fields) do
      sha256 = params["sha256"]

      {:ok,
       %{
         timeout: Map.get(params, "timeout", 60_000),
         max_bytes: Map.get(params, "max_bytes", 64 * 1_048_576),
         sha256: if(sha256, do: String.downcase(sha256)),
         progress: params["progress"]
       }}
    end
  end
end
