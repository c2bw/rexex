defmodule RexEx.ForwardRelay do
  @moduledoc false

  alias RexEx.{Control, Domain}

  @subprotocol "rex.data.bytes.v1"
  @chunk_size 65_536

  def start(owner, client, target, epoch, path, options) do
    monitor = Process.monitor(owner)

    receive do
      {:socket, socket} -> open(socket, monitor, client, target, epoch, path, options)
      {:DOWN, ^monitor, :process, ^owner, _reason} -> :ok
    after
      options.timeout -> :ok
    end
  end

  defp open(socket, monitor, client, target, epoch, path, options) do
    deadline = System.monotonic_time(:millisecond) + options.timeout

    args = %{
      "block_id" => target.block_id,
      "data_ref_id" => RexEx.Protocol.stream_ref("conn:"),
      "subprotocol" => @subprotocol
    }

    result =
      with {:ok, %{"ticket" => ticket}} <-
             Domain.attached(client, target.session_id, "data.connect", args,
               epoch: epoch,
               deadline: deadline
             ),
           {:ok, <<_::128>> = token} <- Base.url_decode64(ticket, padding: false),
           time when time > 0 <- deadline - System.monotonic_time(:millisecond),
           {:ok, control, _metadata} <- Control.open_bytes(path, time, token) do
        try do
          # A paused peer blocks a send. That is idleness, not a failure, so both
          # directions wait as long as an idle relay would.
          control = %{control | send_timeout: options.idle_timeout}

          with :ok <- :inet.setopts(socket, active: :once) do
            state = %{
              tcp: socket,
              control: control,
              down: monitor,
              idle: options.idle_timeout,
              tcp_eof: false,
              wire_eof: false
            }

            consume(state, Control.activate(control))
          end
        after
          Control.discard(control)
        end
      end

    if result != :ok, do: :inet.setopts(socket, linger: {true, 0})
    :gen_tcp.close(socket)
  end

  defp loop(%{tcp: tcp, down: monitor} = state) do
    receive do
      {:tcp, ^tcp, data} when not state.tcp_eof ->
        with {:ok, control} <- send_chunks(state.control, data),
             :ok <- :inet.setopts(tcp, active: :once) do
          loop(%{state | control: control})
        end

      {:tcp_closed, ^tcp} ->
        with {:ok, control} <- Control.send_bytes(state.control, "") do
          loop(%{state | control: control, tcp_eof: true})
        end

      {:tcp_error, ^tcp, reason} ->
        {:error, reason}

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        {:error, :owner_down}

      message ->
        consume(state, Control.receive_message(state.control, message))
    after
      state.idle -> {:error, :idle_timeout}
    end
  end

  defp consume(state, {:ok, control, bytes}) do
    with {:ok, state} <- write_all(%{state | control: control}, bytes), do: loop(state)
  end

  defp consume(state, {:closed, control, bytes, {:websocket_closed, 1000}}) do
    case write_all(%{state | control: control}, bytes) do
      {:ok, %{tcp_eof: true, wire_eof: true}} -> :ok
      _incomplete -> {:error, :incomplete_forward}
    end
  end

  defp consume(_state, {:closed, _control, _bytes, reason}), do: {:error, reason}
  defp consume(_state, {:error, _reason} = error), do: error
  defp consume(state, :unknown), do: loop(state)

  defp write_all(state, []), do: {:ok, state}
  defp write_all(%{wire_eof: true}, [_more | _rest]), do: {:error, :bytes_after_eof}

  defp write_all(state, ["" | rest]) do
    with :ok <- :gen_tcp.shutdown(state.tcp, :write),
         do: write_all(%{state | wire_eof: true}, rest)
  end

  defp write_all(state, [bytes | rest]) do
    with :ok <- :gen_tcp.send(state.tcp, bytes), do: write_all(state, rest)
  end

  defp send_chunks(control, <<first::binary-size(@chunk_size), rest::binary>>)
       when byte_size(rest) > 0 do
    with {:ok, control} <- Control.send_bytes(control, first), do: send_chunks(control, rest)
  end

  defp send_chunks(control, data), do: Control.send_bytes(control, data)
end
