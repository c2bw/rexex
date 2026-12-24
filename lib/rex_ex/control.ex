defmodule RexEx.Control do
  @moduledoc false

  alias Mint.{HTTP, WebSocket}
  alias RexEx.Protocol

  @message_limit 1_048_576
  # Bound bytes passed to the decoder even if the peer never finishes a message.
  @wire_budget 2 * @message_limit

  defstruct [
    :http,
    :websocket,
    :ref,
    :deadline,
    :contract,
    :continuation,
    kind: :control,
    peer_closed: false,
    frames: [],
    initial_messages: [],
    budget: @wire_budget,
    limit: @message_limit,
    # Bounds each send once the connection is active and has no deadline.
    send_timeout: 1_000
  ]

  @behaviour RexEx.Transport

  def server_version(path, timeout) do
    with {:ok, state} <- open(path, timeout) do
      try do
        request_version(state)
      after
        HTTP.close(state.http)
      end
    end
  end

  def open(path, timeout), do: open(path, timeout, nil, %{revision_range: {31, 31}})

  @impl true
  def open(path, timeout, owner, %{revision_range: range} = options) do
    open_websocket(path, timeout, "/api/control", Protocol.subprotocol(), fn state ->
      if owner, do: send(owner, {:dial_phase, self(), :handshaking})

      case handshake(state, range, options[:resume_token]) do
        {:error, {:handshake, :no_common_revision}} when is_nil(owner) ->
          {:error, {:handshake, {:websocket_closed, 1008}}}

        {:ok, control} ->
          verify_host(control, options[:expected_host_id])

        result ->
          result
      end
    end)
  end

  @impl true
  def contract(state), do: state.contract

  @impl true
  def continuation(state), do: state.continuation

  def open_data(path, timeout, <<_::128>> = ticket),
    do: open_data_channel(path, timeout, "rex.data.terminal.v1", :data, <<1, ticket::binary>>)

  def resume_data(path, timeout, token, offset) when offset in 0..18_446_744_073_709_551_615 do
    bytes = RexEx.Secret.reveal(token)

    open_data_channel(
      path,
      timeout,
      "rex.data.terminal.v1",
      :data,
      <<2, bytes::binary, offset::little-64>>
    )
  end

  def open_bytes(path, timeout, <<_::128>> = ticket),
    do: open_data_channel(path, timeout, "rex.data.bytes.v1", :bytes, <<1, ticket::binary>>)

  def send_bytes(%{kind: :bytes} = state, data) when byte_size(data) <= 65_536,
    do: send_frame(state, {:binary, data})

  def read_bytes(%{kind: :bytes} = state, deadline),
    do: next_message(%{state | deadline: deadline})

  def discard(state) do
    HTTP.close(state.http)
    :ok
  end

  defp open_data_channel(path, timeout, protocol, kind, hello) do
    open_websocket(path, timeout, "/api/data", protocol, fn state ->
      state = %{state | kind: kind, limit: 65_536}

      with {:ok, state} <- send_frame(state, {:binary, hello}),
           {:ok, state, binary} <- next_message(state),
           {:ok, metadata} <- Protocol.data_welcome(binary) do
        {:ok, state, metadata}
      end
    end)
  end

  defp open_websocket(path, timeout, endpoint, subprotocol, negotiate) do
    deadline = System.monotonic_time(:millisecond) + timeout

    # OTP requires port 0 for an AF_UNIX address.
    case HTTP.connect(:http, {:local, path}, 0,
           hostname: "localhost",
           protocols: [:http1],
           mode: :passive,
           transport_opts: [timeout: timeout, send_timeout: timeout, send_timeout_close: true],
           max_header_list_size: 16_384
         ) do
      {:ok, conn} ->
        result =
          with {:ok, state} <- upgrade(conn, deadline, endpoint, subprotocol),
               do: negotiate.(state)

        case result do
          {:error, _reason} -> HTTP.close(conn)
          _success -> :ok
        end

        result

      {:error, reason} ->
        {:error, {:connect, reason}}
    end
  end

  @impl true
  def handoff(state, owner) do
    with {:ok, http} <- HTTP.controlling_process(state.http, owner),
         do: {:ok, %{state | http: http}}
  end

  @impl true
  def activate(state) do
    # The upgraded HTTP/1 connection owns a TCP socket, even for AF_UNIX.
    # Rearm once after processing each chunk to bound socket mailbox traffic.
    socket = HTTP.get_socket(state.http)

    initial = Enum.reverse(state.initial_messages)
    state = %{state | initial_messages: [], deadline: nil}

    with {:ok, state, messages} <- handle_frames(state, initial),
         :ok <- :inet.setopts(socket, active: :once),
         do: {:ok, state, messages}
  end

  @impl true
  def receive_message(state, message) do
    socket = HTTP.get_socket(state.http)

    case message do
      {:tcp, ^socket, data} ->
        with {:ok, state} <- decode_chunk(state, data), do: activate(state)

      {:tcp_closed, ^socket} ->
        {:error, :closed}

      {:tcp_error, ^socket, reason} ->
        {:error, reason}

      _other ->
        :unknown
    end
  end

  @impl true
  def send_text(state, text, deadline, authorize) do
    with :ok <- check_size(text, state.limit),
         {:ok, websocket, frame} <- WebSocket.encode(state.websocket, {:text, text}),
         :ok <- prepare_request_send(state, deadline),
         {:ok, _remaining} <- authorize.(),
         {:ok, http} <- WebSocket.stream_request_body(state.http, state.ref, frame) do
      {:ok, %{state | http: http, websocket: websocket}}
    else
      {:error, _connection, _reason} -> {:error, :websocket_send_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp prepare_request_send(state, deadline) do
    case send_timeout(state.http, deadline) do
      :ok -> :ok
      {:error, :timeout} -> {:error, :expired}
      {:error, reason} -> {:error, {:before_send, reason}}
    end
  end

  @impl true
  def close(state) do
    unless state.peer_closed, do: send_frame(state, {:close, 1000, ""})
    HTTP.close(state.http)
    :ok
  end

  defp handle_frames(%{frames: []} = state, messages),
    do: {:ok, state, Enum.reverse(messages)}

  defp handle_frames(%{frames: [frame | frames]} = state, messages) do
    state = %{state | frames: frames}

    case handle_frame(state, frame) do
      {:ok, state, message} -> handle_frames(state, [message | messages])
      {:ok, state} -> handle_frames(state, messages)
      {:closed, state, reason} -> {:closed, state, Enum.reverse(messages), reason}
      {:error, reason} -> {:closed, state, Enum.reverse(messages), reason}
    end
  end

  defp upgrade(conn, deadline, path, subprotocol) do
    headers = [{"host", "localhost"}, {"sec-websocket-protocol", subprotocol}]

    result =
      with :ok <- send_timeout(conn, deadline),
           {:ok, conn, ref} <- WebSocket.upgrade(:ws, conn, path, headers),
           {:ok, conn, headers} <- upgrade_headers(conn, ref, deadline, nil),
           :ok <- validate_subprotocol(headers, subprotocol),
           {:ok, conn, websocket} <- WebSocket.new(conn, ref, 101, headers, mode: :passive) do
        {:ok, %__MODULE__{http: conn, ref: ref, websocket: websocket, deadline: deadline}}
      else
        {:error, _conn, reason} -> {:error, reason}
        {:error, _conn, reason, _responses} -> {:error, reason}
        {:error, reason} -> {:error, reason}
      end

    tag_error(result, :upgrade)
  end

  defp upgrade_headers(conn, ref, deadline, status) do
    with {:ok, timeout} <- remaining(deadline),
         {:ok, conn, responses} <- HTTP.recv(conn, 0, timeout) do
      status =
        Enum.find_value(responses, status, fn
          {:status, ^ref, code} -> code
          _other -> nil
        end)

      headers =
        Enum.find_value(responses, fn
          {:headers, ^ref, headers} -> headers
          _other -> nil
        end)

      case {status, headers} do
        {101, headers} when is_list(headers) -> {:ok, conn, headers}
        {code, _headers} when is_integer(code) and code != 101 -> {:error, {:http_status, code}}
        _incomplete -> upgrade_headers(conn, ref, deadline, status)
      end
    end
  end

  defp validate_subprotocol(headers, subprotocol) do
    offered = for {"sec-websocket-protocol", value} <- headers, do: value

    if offered == [subprotocol],
      do: :ok,
      else: {:error, :wrong_subprotocol}
  end

  defp verify_host(state, nil), do: {:ok, state}

  defp verify_host(state, wanted) do
    with {:ok, request} <- Protocol.request("rexex-identity", "server.status", nil),
         {:ok, state} <- send_frame(state, {:text, request}),
         {:ok, state} <- read_host(state, wanted, [], {0, 0}) do
      {:ok, state}
    else
      {:error, reason} -> {:error, {:identity, reason}}
    end
  end

  defp read_host(_state, _wanted, _messages, {count, bytes})
       when count >= 128 or bytes >= 2 * 1_048_576,
       do: {:error, :initial_event_limit}

  defp read_host(state, wanted, messages, {count, bytes}) do
    with {:ok, state, message} <- next_message(state) do
      case Protocol.incoming(message) do
        {:response, "rexex-identity", _seq,
         {:ok, %{"host_id" => ^wanted, "instance_id" => instance}}}
        when is_binary(instance) ->
          {:ok,
           %{
             state
             | initial_messages: Enum.reverse(messages),
               contract:
                 Map.put(state.contract, :identity, %{host_id: wanted, instance_id: instance})
           }}

        {:response, "rexex-identity", _seq, _other} ->
          {:error, :host_identity_mismatch}

        {:event, _seq, _envelope} ->
          read_host(
            state,
            wanted,
            [message | messages],
            {count + 1, bytes + :erlang.external_size(message)}
          )

        :ignore ->
          read_host(state, wanted, messages, {count + 1, bytes})

        _unexpected ->
          {:error, :invalid_identity_response}
      end
    end
  end

  defp handshake(state, range, token) do
    result =
      with {:ok, state} <- send_frame(state, {:text, Protocol.hello(range, token)}),
           {:ok, state, message} <- next_message(state),
           {:ok, contract} <- Protocol.welcome(message, range) do
        {:ok,
         %{
           state
           | limit: min(state.limit, contract.message_limit),
             contract: contract,
             continuation: Protocol.continuation(message)
         }}
      end

    tag_error(result, :handshake)
  end

  defp request_version(state) do
    request = Protocol.version_request()

    result =
      with :ok <- check_size(request, state.limit),
           {:ok, state} <- send_frame(state, {:text, request}) do
        await_version(state)
      end

    tag_error(result, :rpc)
  end

  defp await_version(state) do
    with {:ok, state, message} <- next_message(state) do
      case Protocol.version_response(message) do
        :skip ->
          await_version(state)

        result ->
          _ = send_frame(state, {:close, 1000, ""})
          result
      end
    end
  end

  defp next_message(state) do
    with {:ok, timeout} <- remaining(state.deadline) do
      read_message(state, timeout)
    end
  end

  defp read_message(%{frames: [frame | frames]} = state, _timeout) do
    state = %{state | frames: frames}

    case handle_frame(state, frame) do
      {:ok, state} -> next_message(state)
      {:closed, _state, reason} -> {:error, reason}
      other -> other
    end
  end

  defp read_message(%{http: conn, ref: ref} = state, timeout) do
    with {:ok, _conn, [{:data, ^ref, data}]} <- WebSocket.recv(conn, 0, timeout),
         {:ok, state} <- decode_chunk(state, data) do
      next_message(state)
    else
      {:error, _conn, reason, _responses} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp decode_chunk(state, data) do
    with :ok <- check_size(data, state.budget),
         {:ok, websocket, frames} <- WebSocket.decode(state.websocket, data) do
      # Keep the byte accounting for a partial message, including one split
      # around control frames. Completed data frames consume their own limit.
      budget =
        if Enum.any?(frames, fn
             {kind, _value} -> kind in [:text, :binary]
             _frame -> false
           end),
           do: @wire_budget - byte_size(data),
           else: state.budget - byte_size(data)

      {:ok, %{state | websocket: websocket, frames: frames, budget: budget}}
    else
      {:error, _websocket, _reason} -> {:error, :invalid_websocket_frame}
      {:error, reason} -> {:error, reason}
    end
  end

  defp handle_frame(%{kind: :control} = state, {:text, json}) do
    with :ok <- check_size(json, state.limit) do
      case JSON.decode(json) do
        {:ok, %{} = message} -> {:ok, state, message}
        _other -> {:error, :invalid_json_object}
      end
    end
  end

  defp handle_frame(%{kind: kind} = state, {:binary, data})
       when kind == :bytes or (kind == :data and byte_size(data) > 0) do
    with :ok <- check_size(data, state.limit), do: {:ok, state, data}
  end

  defp handle_frame(state, {:ping, data}), do: send_frame(state, {:pong, data})
  defp handle_frame(state, {:pong, _data}), do: {:ok, state}

  defp handle_frame(state, {:close, code, reason}) do
    _ = send_frame(state, {:close, code, reason})
    reason = close_reason(state, code, reason)
    {:closed, %{state | peer_closed: true}, reason}
  end

  defp handle_frame(_state, _frame), do: {:error, :invalid_websocket_frame}

  defp close_reason(
         %{kind: :control, contract: nil},
         1008,
         <<"no common API revision:", _::binary>>
       ),
       do: :no_common_revision

  defp close_reason(_state, code, _reason), do: {:websocket_closed, code}

  defp send_frame(state, frame) do
    with {:ok, websocket, data} <- WebSocket.encode(state.websocket, frame),
         :ok <- send_timeout(state.http, state.deadline, state.send_timeout),
         {:ok, conn} <- WebSocket.stream_request_body(state.http, state.ref, data) do
      {:ok, %{state | http: conn, websocket: websocket}}
    else
      {:error, _state, _reason} -> {:error, :websocket_send_failed}
      {:error, reason} -> {:error, reason}
    end
  end

  defp send_timeout(conn, nil, active),
    do: :inet.setopts(HTTP.get_socket(conn), send_timeout: active)

  defp send_timeout(conn, deadline, _active), do: send_timeout(conn, deadline)

  defp send_timeout(conn, deadline) do
    with {:ok, timeout} <- remaining(deadline),
         do: :inet.setopts(HTTP.get_socket(conn), send_timeout: timeout)
  end

  defp check_size(data, limit) when byte_size(data) <= limit, do: :ok
  defp check_size(_data, _limit), do: {:error, :message_limit_exceeded}

  defp remaining(deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      timeout when timeout > 0 -> {:ok, timeout}
      _expired -> {:error, :timeout}
    end
  end

  defp tag_error({:error, %Mint.TransportError{reason: :timeout}}, stage),
    do: {:error, {stage, :timeout}}

  defp tag_error({:error, reason}, stage), do: {:error, {stage, reason}}
  defp tag_error(result, _stage), do: result
end
