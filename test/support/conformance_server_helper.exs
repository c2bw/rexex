defmodule RexEx.Test.ConformanceServer do
  @moduledoc """
  Reusable scripted Unix-socket WebSocket mock server for offline RexEx
  conformance tests.

  Runs the real HTTP/1.1 WebSocket upgrade and `rex.control.v1` handshake over
  an isolated Unix socket so tests exercise `Mint` and `Mint.WebSocket` without
  requiring a live Rex server.
  """

  alias RexEx.Test.ControlServer

  @timeout 5_000

  @doc """
  Starts a scripted control server on an isolated Unix socket.

  Options:
  - `:revision` — negotiated API revision to return in `welcome` (default `31`).
  - `:max_message_bytes` — advertised `limits.max_message_bytes` (default `1_048_576`).
  - `:handler` — `fn method, payload, state -> action` where `action` is:
    - `{:reply, result_map, new_state}`
    - `{:reply_with_events, [event_payload], result_map, new_state}`
    - `{:error, code, status, message, new_state}`
    - `{:defer, key, new_state}` (reply later via `push_reply/4`)
    - `:close`
  - `:state` — initial handler state (default `%{}`).
  - `:accepts` — number of sequential connections to accept (default `1`).

  Returns `{socket_path, server_pid}`.
  """
  def start(opts \\ []) do
    revision = Keyword.get(opts, :revision, 31)
    max_bytes = Keyword.get(opts, :max_message_bytes, 1_048_576)
    handler = Keyword.get(opts, :handler, &default_handler/3)
    initial_state = Keyword.get(opts, :state, %{})
    accepts = Keyword.get(opts, :accepts, 1)

    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    dir = Path.join(socket_tmp_dir(), "rexex-conf-" <> suffix)
    File.mkdir!(dir)
    File.chmod!(dir, 0o700)
    path = Path.join(dir, "conformance socket.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}])

    pid =
      spawn_link(fn ->
        try do
          accept_loop(listener, accepts, %{
            revision: revision,
            max_bytes: max_bytes,
            handler: handler,
            user_state: initial_state,
            seq: 0,
            deferred: %{}
          })
        after
          :gen_tcp.close(listener)
        end
      end)

    ExUnit.Callbacks.on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :normal)
      File.rm_rf!(dir)
    end)

    {path, pid}
  end

  @doc "Pushes an unsolicited event payload to the active connection with an explicit or auto-incremented seq."
  def push_event(server, payload, seq \\ nil), do: send(server, {:push_event, payload, seq})

  @doc "Sends a deferred RPC response by its defer key."
  def push_reply(server, key, result), do: send(server, {:push_reply, key, result})

  @doc "Forces the active connection closed to test reconnect and gap behavior."
  def drop_connection(server), do: send(server, :drop_connection)

  defp accept_loop(_listener, 0, _ctx), do: :ok

  defp accept_loop(listener, remaining, ctx) do
    case :gen_tcp.accept(listener, @timeout) do
      {:ok, socket} ->
        ctx =
          try do
            handle_connection(socket, ctx)
          after
            :gen_tcp.close(socket)
          end

        accept_loop(listener, remaining - 1, %{ctx | seq: 0, deferred: %{}})

      {:error, :timeout} ->
        :ok
    end
  end

  defp handle_connection(socket, ctx) do
    ControlServer.upgrade(socket)
    {1, hello_json} = ControlServer.read_frame(socket)

    %{"type" => "hello", "api_revision" => max_rev, "api_min_revision" => min_rev} =
      JSON.decode!(hello_json)

    if ctx.revision in min_rev..max_rev do
      ControlServer.send_json(socket, %{
        "type" => "welcome",
        "protocol" => "rex.control.v1",
        "api_revision" => ctx.revision,
        "limits" => %{"max_message_bytes" => ctx.max_bytes}
      })

      :inet.setopts(socket, active: true)
      serve_loop(socket, <<>>, ctx)
    else
      :gen_tcp.send(socket, ControlServer.frame(8, <<1008::16, "unsupported">>))
      ctx
    end
  end

  defp serve_loop(socket, buffer, ctx) do
    receive do
      {:tcp, ^socket, chunk} ->
        case consume_frames(socket, buffer <> chunk, ctx) do
          {:cont, rest, next_ctx} -> serve_loop(socket, rest, next_ctx)
          {:stop, next_ctx} -> next_ctx
        end

      {:tcp_closed, ^socket} ->
        ctx

      {:tcp_error, ^socket, _reason} ->
        ctx

      {:push_event, payload, explicit_seq} ->
        seq = explicit_seq || ctx.seq + 1
        ControlServer.send_json(socket, %{"type" => "event", "seq" => seq, "payload" => payload})
        serve_loop(socket, buffer, %{ctx | seq: max(ctx.seq, seq)})

      {:push_reply, key, result} ->
        case Map.pop(ctx.deferred, key) do
          {nil, _deferred} ->
            serve_loop(socket, buffer, ctx)

          {req_id, deferred} ->
            ControlServer.send_json(socket, %{
              "type" => "response",
              "id" => req_id,
              "seq" => ctx.seq,
              "payload" => result
            })

            serve_loop(socket, buffer, %{ctx | deferred: deferred})
        end

      :drop_connection ->
        ctx
    after
      @timeout ->
        ctx
    end
  end

  defp consume_frames(socket, buffer, ctx) do
    case decode_client_frame(buffer) do
      {:ok, 8, _payload, _rest} ->
        :gen_tcp.send(socket, ControlServer.frame(8, <<1000::16>>))
        {:stop, ctx}

      {:ok, 9, payload, rest} ->
        :gen_tcp.send(socket, ControlServer.frame(10, payload))
        consume_frames(socket, rest, ctx)

      {:ok, 1, payload, rest} ->
        case handle_request(socket, JSON.decode!(payload), ctx) do
          {:cont, next_ctx} -> consume_frames(socket, rest, next_ctx)
          {:stop, next_ctx} -> {:stop, next_ctx}
        end

      :more ->
        {:cont, buffer, ctx}
    end
  end

  defp handle_request(socket, %{"type" => "request", "id" => id, "method" => method} = req, ctx) do
    payload = Map.get(req, "payload", %{})

    case ctx.handler.(method, payload, ctx.user_state) do
      {:reply, result, next_state} ->
        ControlServer.send_json(socket, %{
          "type" => "response",
          "id" => id,
          "seq" => ctx.seq,
          "payload" => result
        })

        {:cont, %{ctx | user_state: next_state}}

      {:reply_with_events, events, result, next_state} ->
        ControlServer.send_json(socket, %{
          "type" => "response",
          "id" => id,
          "seq" => ctx.seq,
          "payload" => result
        })

        next_seq =
          Enum.reduce(events, ctx.seq, fn ev, seq ->
            s = seq + 1
            ControlServer.send_json(socket, %{"type" => "event", "seq" => s, "payload" => ev})
            s
          end)

        {:cont, %{ctx | user_state: next_state, seq: next_seq}}

      {:error, code, status, message, next_state} ->
        ControlServer.send_json(socket, %{
          "type" => "response",
          "id" => id,
          "seq" => ctx.seq,
          "error" => %{"code" => code, "status" => status, "message" => message}
        })

        {:cont, %{ctx | user_state: next_state}}

      {:defer, key, next_state} ->
        {:cont, %{ctx | user_state: next_state, deferred: Map.put(ctx.deferred, key, id)}}

      :close ->
        {:stop, ctx}
    end
  end

  defp decode_client_frame(
         <<1::1, 0::3, opcode::4, 1::1, 126::7, size::16, mask::binary-size(4), rest::binary>>
       )
       when byte_size(rest) >= size do
    <<masked::binary-size(^size), tail::binary>> = rest
    {:ok, opcode, unmask(masked, mask, size), tail}
  end

  defp decode_client_frame(
         <<1::1, 0::3, opcode::4, 1::1, size::7, mask::binary-size(4), rest::binary>>
       )
       when size < 126 and byte_size(rest) >= size do
    <<masked::binary-size(^size), tail::binary>> = rest
    {:ok, opcode, unmask(masked, mask, size), tail}
  end

  defp decode_client_frame(_incomplete), do: :more

  defp unmask(_masked, _mask, 0), do: <<>>

  defp unmask(masked, mask, size) do
    key_stream = :binary.copy(mask, div(size + 3, 4))
    :crypto.exor(masked, binary_part(key_stream, 0, size))
  end

  defp default_handler("server.version", _payload, state) do
    {:reply, %{"rex_version" => "1.0.1-mock", "platform" => "linux", "dirty" => false}, state}
  end

  defp default_handler(_method, _payload, state) do
    {:error, "method_not_found", 404, "not implemented", state}
  end

  defp socket_tmp_dir do
    if :os.type() == {:unix, :darwin}, do: "/private/tmp", else: System.tmp_dir!()
  end
end
