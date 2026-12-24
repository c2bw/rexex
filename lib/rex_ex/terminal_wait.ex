defmodule RexEx.TerminalWait do
  @moduledoc false

  alias RexEx.{Config, Domain, Error, Events, Target, Terminals}

  @format "com.superlogical.terminal.format"
  @process "com.superlogical.terminal.process"

  def exit(client, target, opts) do
    exit_until(client, target, opts, nil)
  end

  def exit_until(client, target, opts, explicit_deadline) do
    with {:ok, params} <- Domain.params(opts, %{timeout: &Config.valid_timeout?/1}) do
      deadline =
        explicit_deadline ||
          System.monotonic_time(:millisecond) + Map.get(params, "timeout", 5_000)

      listen_until(client, target, deadline, fn wait ->
        case call(wait, @process, %{}) |> Terminals.process_result() do
          {:ok, %{"last_exit" => nil}} -> await_exit(wait)
          {:ok, %{"last_exit" => exit}} -> {:ok, exit}
          {:error, _error} = error -> prefer_exit(signal(wait, 0), error)
        end
      end)
    end
  end

  def output(client, target, matcher, opts) do
    fields = %{
      timeout: &Config.valid_timeout?/1,
      poll_interval: &(is_integer(&1) and &1 in 25..1_000),
      max_bytes: &(is_integer(&1) and &1 in 1..262_144),
      since: &Domain.string/1
    }

    with :ok <- validate_matcher(matcher),
         {:ok, params} <- Domain.params(opts, fields) do
      listen(client, target, params, fn wait ->
        config = %{
          matcher: matcher,
          poll: Map.get(params, "poll_interval", 100),
          since: Map.get(params, "since"),
          size: Map.get(params, "max_bytes", 65_536)
        }

        await_output(wait, config, true)
      end)
    end
  end

  defp listen(client, target, params, fun) do
    deadline = System.monotonic_time(:millisecond) + Map.get(params, "timeout", 5_000)
    listen_until(client, target, deadline, fun)
  end

  defp listen_until(client, target, deadline, fun) do
    ticket = RexEx.Request.ticket()

    with {:ok, [epoch: epoch, deadline: ^deadline]} <- Target.options(client, target, deadline),
         {:ok, ref, lease} <- Events.target_lifecycle(client, target, deadline, ticket) do
      wait = %{client: client, target: target, ref: ref, lease: lease, deadline: deadline}

      try do
        if epoch == lease, do: fun.(wait), else: Error.result(:connection_changed)
      after
        Events.cancel(ref, ticket)
      end
    end
  end

  defp await_exit(wait) do
    case signal(wait, remaining(wait)) do
      {:exit, exit} -> {:ok, exit}
      :tick -> Error.result(:timeout)
      {:error, _error} = error -> error
    end
  end

  defp prefer_exit({:exit, exit}, _error), do: {:ok, exit}
  defp prefer_exit(:tick, error), do: error
  defp prefer_exit({:error, _error} = error, _original), do: error

  defp await_output(wait, config, check_process \\ false) do
    case snapshot(wait, config) do
      {:ok, :waiting} ->
        if check_process, do: check_exit(wait, config), else: wait_for_change(wait, config)

      {:error, %Error{kind: :block_closed}} = error ->
        case signal(wait, 0) do
          {:exit, exit} -> Error.result(:exited_without_match, exit)
          {:error, _error} = loss -> loss
          :tick -> error
        end

      result ->
        result
    end
  end

  defp check_exit(wait, config) do
    case call(wait, @process, %{}) |> Terminals.process_result() do
      {:ok, %{"last_exit" => nil}} ->
        wait_for_change(wait, config)

      {:ok, %{"last_exit" => exit}} ->
        final_snapshot(wait, config, exit)

      {:error, %Error{kind: :block_closed}} = error ->
        case signal(wait, 0) do
          {:exit, exit} -> Error.result(:exited_without_match, exit)
          :tick -> error
          {:error, _error} = error -> error
        end

      {:error, _error} = error ->
        error
    end
  end

  defp final_snapshot(wait, config, exit) do
    case snapshot(wait, config) do
      {:ok, :waiting} -> Error.result(:exited_without_match, exit)
      {:error, %Error{kind: :block_closed}} -> Error.result(:exited_without_match, exit)
      result -> result
    end
  end

  defp wait_for_change(wait, config) do
    case signal(wait, min(config.poll, remaining(wait))) do
      {:exit, exit} ->
        final_snapshot(wait, config, exit)

      :tick ->
        if remaining(wait) > 0, do: await_output(wait, config), else: Error.result(:timeout)

      {:error, _error} = error ->
        error
    end
  end

  defp snapshot(wait, config) do
    with {:ok, %{"content" => content} = result} <-
           call(wait, @format, %{"trim" => true, "max_bytes" => config.size})
           |> Terminals.snapshot(),
         :ok <- complete_snapshot(result),
         {:ok, text} <- search_text(content, config.since) do
      if matches?(text, config.matcher), do: {:ok, result}, else: {:ok, :waiting}
    end
  end

  defp complete_snapshot(%{"id" => id}) when not is_nil(id), do: Error.result(:truncated_snapshot)
  defp complete_snapshot(%{"eof" => false}), do: Error.result(:truncated_snapshot)
  defp complete_snapshot(_result), do: :ok

  defp search_text(content, nil), do: {:ok, content}

  defp search_text(content, prefix) do
    if String.starts_with?(content, prefix) do
      size = byte_size(prefix)
      {:ok, binary_part(content, size, byte_size(content) - size)}
    else
      Error.result(:snapshot_alignment_lost)
    end
  end

  defp call(%{target: %Target{session_id: sid, block_id: bid}} = wait, method, args) do
    params = %{"block_id" => bid, "args" => args}

    case Domain.attached(wait.client, sid, method, params,
           epoch: wait.lease,
           deadline: wait.deadline
         ) do
      {:error, %Error{kind: :server, reason: %{"code" => code}}}
      when code in ["not_found", "session_not_found"] ->
        Error.result(:block_closed)

      {:error, %Error{kind: kind}}
      when kind in [:not_ready, :connection_changed, :client_stopped] ->
        Error.result(:event_loss, :disconnected)

      result ->
        result
    end
  end

  # Every lifecycle event ends the wait and its subscription, so none needs an
  # acknowledgement that could outlast the deadline.
  defp signal(%{ref: ref}, timeout) do
    receive do
      {:rex_ex, ^ref, {:event, envelope}} ->
        lifecycle(envelope)

      {:rex_ex, ^ref, {:error, _error} = error} ->
        error
    after
      timeout -> :tick
    end
  end

  defp lifecycle(%{"payload" => %{"type" => "session_destroyed"}}),
    do: Error.result(:block_closed)

  defp lifecycle(%{"payload" => %{"payload" => %{"event" => %{"type" => "block_closed"}}}}),
    do: Error.result(:block_closed)

  defp lifecycle(%{
         "payload" => %{
           "payload" => %{
             "event" => %{"payload" => %{"payload" => %{"exit_code" => code} = exit}}
           }
         }
       })
       when is_integer(code),
       do: {:exit, exit}

  defp lifecycle(_malformed),
    do: Error.result(:invalid_response, :terminal_event, :server_replied)

  defp validate_matcher(matcher) when is_binary(matcher) and byte_size(matcher) > 0, do: :ok
  defp validate_matcher(%Regex{}), do: :ok
  defp validate_matcher(_invalid), do: Error.result(:invalid_matcher)

  defp matches?(text, matcher) when is_binary(matcher),
    do: :binary.match(text, matcher) != :nomatch

  defp matches?(text, %Regex{} = matcher), do: Regex.match?(matcher, text)

  defp remaining(wait), do: max(wait.deadline - System.monotonic_time(:millisecond), 0)
end
