defmodule RexEx.Terminals do
  @moduledoc "Terminal input, snapshots, and process information."

  alias RexEx.{Blocks, Clients, Domain, Error, Generated, Target, TerminalStream, TerminalWait}

  @doc "Queues terminal input and returns the number of bytes accepted."
  @spec write(RexEx.client(), Target.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def write(client, target, data) do
    if Domain.string(data) do
      case Blocks.call_method(client, target, "com.superlogical.terminal.write", %{"data" => data}) do
        {:ok, %{"bytes_written" => bytes}} when is_integer(bytes) and bytes >= 0 -> {:ok, bytes}
        {:ok, _other} -> Domain.invalid_response()
        {:error, _error} = error -> error
      end
    else
      Error.result(:invalid_input)
    end
  end

  @doc "Queues input followed by a newline. A running shell interprets the input."
  @spec write_line(RexEx.client(), Target.t(), String.t()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def write_line(client, target, line) when is_binary(line),
    do: write(client, target, line <> "\n")

  def write_line(_client, _target, _line), do: Error.result(:invalid_input)

  @doc """
  Sends an interrupt byte (`<<3>>`, Ctrl+C / ETX) to the terminal via `write/3`.

  Whether the running program receives SIGINT depends on the terminal's
  `signals` input mode (inspectable with `input_mode/2`). Like other terminal
  input, this does not guarantee process termination.
  """
  @spec interrupt(RexEx.client(), Target.t()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def interrupt(client, target), do: write(client, target, <<3>>)

  @doc """
  Builds a physical key event map accepted by `send_key/4` and `RexEx.Clients.key/4`.

  `key` is a nonempty key name string (such as `"enter"`, `"escape"`, or `"c"`).
  Optional fields: `:action` (default `"press"`), `:mods` (default `""`),
  `:consumed_mods` (default `""`), `:text` (default `""`),
  `:unshifted_codepoint` (default `0`), and `:composing` (default `false`).
  Invalid options raise `ArgumentError`.
  """
  @spec key_event(String.t(), keyword()) :: Clients.key_event()
  def key_event(key, opts \\ []) when is_binary(key) and byte_size(key) > 0 do
    fields = %{
      action: &Domain.string/1,
      mods: &Domain.string/1,
      consumed_mods: &Domain.string/1,
      text: &Domain.string/1,
      unshifted_codepoint: &Domain.nonnegative/1,
      composing: &is_boolean/1
    }

    case Domain.params(opts, fields) do
      {:ok, params} ->
        %{
          "key" => key,
          "action" => Map.get(params, "action", "press"),
          "mods" => Map.get(params, "mods", ""),
          "consumed_mods" => Map.get(params, "consumed_mods", ""),
          "text" => Map.get(params, "text", ""),
          "unshifted_codepoint" => Map.get(params, "unshifted_codepoint", 0),
          "composing" => Map.get(params, "composing", false)
        }

      {:error, _error} ->
        raise ArgumentError, "invalid Rex key event options"
    end
  end

  @doc """
  Routes a physical key event through the sending Rex client's key bindings.
  Delegates to `RexEx.Clients.key/4`.
  """
  @spec send_key(RexEx.client(), Target.t(), Clients.key_event(), keyword()) ::
          {:ok, boolean()} | {:error, Error.t()}
  def send_key(client, target, key, opts \\ []), do: Clients.key(client, target, key, opts)

  @doc """
  Sends a paste event directly to a terminal. The running program's
  bracketed-paste mode determines how it interprets newlines. Rex acknowledges
  receipt of the event before the program necessarily acts on the input.
  """
  @spec paste(RexEx.client(), Target.t(), String.t()) :: :ok | {:error, Error.t()}
  def paste(client, %Target{session_id: sid, block_id: bid} = target, text)
      when is_binary(sid) and sid != "" and is_binary(bid) and bid != "" do
    if Domain.string(text) do
      args = %{
        "session_id" => sid,
        "block_id" => bid,
        "event" => %{"type" => "paste", "payload" => %{"text" => text}}
      }

      Domain.unit(Generated.reviewed(client, "block.event", args, target))
    else
      Error.result(:invalid_input)
    end
  end

  def paste(_client, _target, _text), do: Error.result(:invalid_target)

  @doc "Clears the screen and scrollback, keeping the terminal's current line."
  @spec clear(RexEx.client(), Target.t()) :: :ok | {:error, Error.t()}
  def clear(client, target),
    do: Domain.unit(Generated.reviewed(client, "com.superlogical.terminal.clear", %{}, target))

  @doc "Resets the terminal's state."
  @spec reset(RexEx.client(), Target.t()) :: :ok | {:error, Error.t()}
  def reset(client, target),
    do: Domain.unit(Generated.reviewed(client, "com.superlogical.terminal.reset", %{}, target))

  @doc """
  Reads a terminal snapshot as a map containing `"content"`. Options include
  `:format` (`"text"`, `"html"` or `"vt"`), `:trim`, `:unwrap` and
  `:max_bytes`. A returned `"id"` indicates a partial snapshot.
  """
  @spec read(RexEx.client(), Target.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def read(client, target, opts \\ []), do: read_until(client, target, opts, nil)

  @doc false
  def read_until(client, %Target{session_id: sid, block_id: bid} = target, opts, deadline) do
    fields = %{
      format: &(&1 in ["text", "html", "vt"]),
      trim: &is_boolean/1,
      unwrap: &is_boolean/1,
      max_bytes: &Domain.nonnegative/1
    }

    with {:ok, params} <- Domain.params(opts, fields),
         {:ok, scope_opts} <- Target.options(client, target, deadline) do
      client
      |> Domain.attached(
        sid,
        "com.superlogical.terminal.format",
        %{"block_id" => bid, "args" => params},
        scope_opts
      )
      |> snapshot()
    end
  end

  def read_until(_client, _target, _opts, _deadline), do: Error.result(:invalid_target)

  @doc """
  Reads a chunk of an explicitly identified stored terminal result, such as a
  partial snapshot returned by `read/3`. Use a positive result ID, a starting
  byte `:offset` (default 0) and optional `:max_bytes` for the JSON-encoded text.
  Use the returned `"eof"` flag and advance by the byte size of `"data"`.
  """
  @spec read_blob(RexEx.client(), Target.t(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def read_blob(client, target, result_id, opts \\ [])

  def read_blob(client, target, result_id, opts) when is_integer(result_id) and result_id > 0 do
    with {:ok, args} <-
           Domain.params(opts, %{offset: &Domain.nonnegative/1, max_bytes: &Domain.nonnegative/1}) do
      args = Map.put(args, "id", result_id)

      case Generated.reviewed(client, "com.superlogical.terminal.blob_read", args, target) do
        {:ok, %{"id" => ^result_id, "total" => total, "eof" => eof, "data" => data} = result}
        when is_integer(total) and total >= 0 and is_boolean(eof) and is_binary(data) ->
          {:ok, result}

        {:ok, _invalid} ->
          Domain.invalid_response()

        {:error, _error} = error ->
          error
      end
    end
  end

  def read_blob(_client, _target, _result_id, _opts), do: Error.result(:invalid_blob_id)

  @doc "Reads terminal process information, including its most recent exit status."
  @spec process_info(RexEx.client(), Target.t()) :: {:ok, map()} | {:error, Error.t()}
  def process_info(client, target) do
    client
    |> Blocks.call_method(target, "com.superlogical.terminal.process", %{})
    |> process_result()
  end

  @doc """
  Waits for the terminal's own program to exit. If it has already exited, the
  process snapshot supplies the status. Returns a map containing `"exit_code"`.

  The optional `:timeout` is in milliseconds (default 5,000). For commands
  entered into an interactive shell, use an output marker because the shell
  itself can continue running.
  """
  @spec wait_for_exit(RexEx.client(), Target.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def wait_for_exit(client, target, opts \\ []), do: TerminalWait.exit(client, target, opts)

  @doc """
  Waits for a literal nonempty binary or regular expression in observable
  terminal output. Returns the matching snapshot. A bounded periodic snapshot
  read detects output while control events report lifecycle changes.

  The wait accepts `:timeout` (default 5,000 ms), `:poll_interval` (25–1,000 ms,
  default 100), and `:max_bytes` (1–262,144, default 65,536). A `:since` value
  from an earlier complete trimmed snapshot limits matches to the appended
  text when that snapshot is still an exact prefix. Partial snapshots and
  ambiguous alignment are explicit errors. Without a baseline, existing
  visible output and echoed input can match.
  """
  @spec wait_for_output(RexEx.client(), Target.t(), binary() | Regex.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def wait_for_output(client, target, matcher, opts \\ []),
    do: TerminalWait.output(client, target, matcher, opts)

  @doc "Reads the terminal title and any reported owner."
  @spec title(RexEx.client(), Target.t()) :: {:ok, map()} | {:error, Error.t()}
  def title(client, target), do: metadata(client, target, "com.superlogical.terminal.title")

  @doc "Reads the last reported working directory. Rex can omit it."
  @spec pwd(RexEx.client(), Target.t()) :: {:ok, map()} | {:error, Error.t()}
  def pwd(client, target), do: metadata(client, target, "com.superlogical.terminal.pwd")

  @doc "Reads the server's observed terminal ports, including its completeness status."
  @spec ports(RexEx.client(), Target.t()) :: {:ok, map()} | {:error, Error.t()}
  def ports(client, target), do: metadata(client, target, "com.superlogical.terminal.ports")

  @doc "Reads structured Rex Program Status Protocol records reported by terminal programs."
  @spec program_status(RexEx.client(), Target.t()) :: {:ok, map()} | {:error, Error.t()}
  def program_status(client, target),
    do: metadata(client, target, "com.superlogical.terminal.program_status")

  @doc """
  Sets this client's desired terminal size. The current owner controls the
  effective size. Optional pixel dimensions are `:cell_width_px` and
  `:cell_height_px`.
  """
  @spec request_size(RexEx.client(), Target.t(), pos_integer(), pos_integer(), keyword()) ::
          :ok | {:error, Error.t()}
  def request_size(client, target, columns, rows, opts \\ [])

  def request_size(client, target, columns, rows, opts)
      when is_integer(columns) and columns > 0 and is_integer(rows) and rows > 0 do
    with {:ok, args} <-
           Domain.params(opts, %{
             cell_width_px: &Domain.nonnegative/1,
             cell_height_px: &Domain.nonnegative/1
           }) do
      args = Map.merge(args, %{"columns" => columns, "rows" => rows})
      Domain.unit(Generated.reviewed(client, "com.superlogical.terminal.resize", args, target))
    end
  end

  def request_size(_client, _target, _columns, _rows, _opts), do: Error.result(:invalid_options)

  @doc """
  Lists a directory on the Rex machine through the terminal. Rex interprets
  relative paths using the terminal's reported working directory. Optional
  `:prefix`, `:files`, and `:limit` filter results. A filesystem failure can
  be represented by a status and empty entries in a successful Rex reply.
  """
  @spec list_dir(RexEx.client(), Target.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, Error.t()}
  def list_dir(client, target, path, opts \\ []) do
    fields = %{
      prefix: &Domain.string/1,
      files: &is_boolean/1,
      limit: &(is_integer(&1) and &1 > 0)
    }

    with true <- Domain.string(path) and not String.contains?(path, <<0>>),
         {:ok, args} <- Domain.params(opts, fields) do
      case Generated.reviewed(
             client,
             "com.superlogical.terminal.list_dir",
             Map.put(args, "path", path),
             target
           ) do
        {:ok, %{"status" => status, "entries" => entries} = reply} when is_binary(status) ->
          if is_nil(entries) or
               (is_list(entries) and
                  Enum.all?(entries, &match?(%{"name" => name} when is_binary(name), &1))),
             do: {:ok, reply},
             else: Domain.invalid_response()

        {:ok, _invalid} ->
          Domain.invalid_response()

        {:error, _error} = error ->
          error
      end
    else
      false -> Error.result(:invalid_path)
      {:error, _error} = error -> error
    end
  end

  @doc "Returns terminal dimensions in cells and pixels, plus the size owner and requests."
  @spec size(RexEx.client(), Target.t()) :: {:ok, map()} | {:error, Error.t()}
  def size(client, target) do
    case metadata(client, target, "com.superlogical.terminal.size") do
      {:ok,
       %{
         "columns" => columns,
         "rows" => rows,
         "cell_width_px" => width,
         "cell_height_px" => height,
         "owner" => owner,
         "desired" => desired
       } = value}
      when is_integer(columns) and columns >= 0 and is_integer(rows) and rows >= 0 and
             is_integer(width) and width >= 0 and is_integer(height) and height >= 0 and
             (is_nil(owner) or is_binary(owner)) and is_list(desired) ->
        {:ok, value}

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  @doc "Returns the terminal's reported echo, canonical input and signal flags."
  @spec input_mode(RexEx.client(), Target.t()) :: {:ok, map()} | {:error, Error.t()}
  def input_mode(client, target) do
    case metadata(client, target, "com.superlogical.terminal.input_mode") do
      {:ok, %{"echo" => echo, "canonical" => canonical, "signals" => signals} = value}
      when is_boolean(echo) and is_boolean(canonical) and is_boolean(signals) ->
        {:ok, value}

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  @doc "Returns the terminal mode records reported by Rex."
  @spec modes(RexEx.client(), Target.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def modes(client, target),
    do: records(client, target, "com.superlogical.terminal.modes", "modes")

  @doc "Returns Program Resume records. Entries can include command arguments and paths."
  @spec program_resume_records(RexEx.client(), Target.t()) :: {:ok, [map()]} | {:error, Error.t()}
  def program_resume_records(client, target),
    do: records(client, target, "com.superlogical.terminal.program_resume_records", "records")

  defp records(client, target, method, field) do
    case metadata(client, target, method) do
      {:ok, %{^field => values}} when is_list(values) ->
        if Enum.all?(values, &Domain.object/1), do: {:ok, values}, else: Domain.invalid_response()

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  defp metadata(client, target, method),
    do: Generated.reviewed(client, method, %{}, target) |> Domain.result_map()

  @typedoc "An experimental stream owner and its local delivery reference."
  @type stream_subscription :: {pid(), reference()}

  @doc """
  Experimentally subscribes to the raw terminal data stream. A target has one
  data connection per client, shared by local subscribers.

  The returned tuple is `{owner, ref}`. Receive
  `{:rex_ex, ref, {:ready, %{channel_nonce: nonce, starts_at: offset}}}` followed
  by `{:rex_ex, ref, {:data, binary}}`. The offset is `:beginning` for the
  beginning of the stream, or `:live` when joining after bytes were delivered.
  Bytes may split UTF-8 or terminal escape sequences and include the raw
  terminal snapshot and in-band metadata. Credit and buffer options match
  `RexEx.Events.subscribe/2`. A data or control connection loss or overflow
  ends delivery with a `:stream_loss` error unless an opted-in data resume
  confirms the same channel at the consumed byte offset. A successful resume
  emits `{:rex_ex, ref, {:resumed, %{offset: offset}}}`.
  """
  @spec subscribe_stream(RexEx.client(), Target.t(), keyword()) ::
          {:ok, stream_subscription()} | {:error, Error.t()}
  def subscribe_stream(client, target, opts \\ []),
    do: TerminalStream.subscribe(client, target, opts)

  @doc """
  Returns a lazy stream of `{:ready, metadata}`, `{:data, bytes}`,
  `{:resumed, metadata}`, or one final `{:error, error}`. It subscribes
  on enumeration and releases the subscription on halt or completion.
  `:idle_timeout` bounds each wait for a delivery (default 5,000 ms).
  """
  @spec stream(RexEx.client(), Target.t(), keyword()) :: Enumerable.t()
  def stream(client, target, opts \\ []) do
    {timeout, opts} = Keyword.pop(opts, :idle_timeout, 5_000)

    Stream.resource(
      fn ->
        if RexEx.Config.valid_timeout?(timeout),
          do: subscribe_stream(client, target, opts),
          else: Error.result(:invalid_options)
      end,
      &stream_next(&1, timeout),
      fn
        {:ok, sub} -> unsubscribe_stream(sub)
        _finished -> :ok
      end
    )
  end

  defp stream_next({:ok, {_pid, ref} = subscription} = state, timeout) do
    receive do
      {:rex_ex, ^ref, {:data, _bytes} = item} ->
        case ack_stream(subscription) do
          :ok ->
            {[item], state}

          {:error, %Error{kind: :subscription_lost}} ->
            # Keep state so any queued {:stream_loss} message is delivered next.
            {[item], state}

          {:error, _ack_err} = error ->
            unsubscribe_stream(subscription)
            {[item], {:emit_and_halt, error}}
        end

      {:rex_ex, ^ref, {:error, _error} = error} ->
        unsubscribe_stream(subscription)
        {[error], :finished}

      {:rex_ex, ^ref, item} ->
        {[item], state}
    after
      timeout ->
        unsubscribe_stream(subscription)
        {[Error.result(:stream_timeout)], :finished}
    end
  end

  defp stream_next({:emit_and_halt, item}, _timeout), do: {[item], :finished}
  defp stream_next({:error, _error} = error, _timeout), do: {[error], :finished}
  defp stream_next(:finished, _timeout), do: {:halt, :finished}

  @doc "Acknowledges consumed byte chunks on an experimental terminal stream."
  @spec ack_stream(stream_subscription(), pos_integer()) :: :ok | {:error, Error.t()}
  def ack_stream(subscription, count \\ 1), do: TerminalStream.ack(subscription, count)

  @doc "Unsubscribes the caller. The data socket closes when its last subscriber leaves."
  @spec unsubscribe_stream(stream_subscription()) :: :ok
  def unsubscribe_stream(subscription), do: TerminalStream.unsubscribe(subscription)

  @doc false
  def snapshot({:ok, %{"content" => content} = value}) when is_binary(content), do: {:ok, value}
  def snapshot({:ok, _other}), do: Domain.invalid_response()
  def snapshot({:error, _error} = error), do: error

  @doc false
  def process_result({:ok, %{"last_exit" => nil} = result}), do: {:ok, result}

  def process_result({:ok, %{"last_exit" => %{"exit_code" => code}} = result})
      when is_integer(code),
      do: {:ok, result}

  def process_result({:ok, _other}), do: Domain.invalid_response()
  def process_result({:error, _error} = error), do: error
end
