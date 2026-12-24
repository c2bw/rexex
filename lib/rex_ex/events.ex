defmodule RexEx.Events do
  @moduledoc """
  Bounded subscriptions to the Rex events received on a client.

  Events arrive as `{:rex_ex, subscription, {:event, envelope}}`. Acknowledge
  deliveries after processing them to grant more credit. On overflow, a wire
  gap, a drop notice, or a disconnect, the subscription ends and receives
  `{:rex_ex, subscription, {:error, %RexEx.Error{kind: :event_loss}}}`.
  """

  import RexEx.Domain, only: [id: 1]
  alias RexEx.{Config, Domain, Error, Event, Request, Sessions, Target}

  @opaque subscription :: reference()

  @doc """
  Subscribes the calling process to the events already received by the client.

  `:credit` is the maximum number of unacknowledged deliveries (default 8,
  range 1–64). `:buffer` is the maximum number of queued events (default 32,
  range 0–256). Both also share a byte limit. Use `subscribe_session/3` for
  an initial session snapshot and subsequent events.
  """
  @spec subscribe(RexEx.client(), keyword()) :: {:ok, subscription()} | {:error, Error.t()}
  def subscribe(client, opts \\ []) do
    with {:ok, deadline} <- Request.deadline(client),
         {:ok, ref, _lease} <- subscribe_scope(client, :all, opts, deadline),
         do: {:ok, ref}
  end

  @doc """
  Attaches to one session and returns its snapshot with a subscription.

  The connection buffers events before attaching, discards buffered events
  covered by the returned event watermark, and delivers subsequent events in
  order. The queue must be large enough for events arriving during attachment.
  """
  @spec subscribe_session(RexEx.client(), String.t(), keyword()) ::
          {:ok, subscription(), Sessions.attachment()} | {:error, Error.t()}
  def subscribe_session(client, session_id, opts \\ [])

  def subscribe_session(client, session_id, opts) when id(session_id) do
    ticket = Request.ticket()

    with {:ok, deadline} <- Request.deadline(client),
         {:ok, ref, lease} <-
           subscribe_scope(client, {:session, session_id}, opts, deadline, ticket) do
      result =
        with {:ok, %{payload: %{"client_id" => id, "view" => view}, seq: seq}} <-
               RexEx.connection_call(
                 client,
                 {:attach, session_id, :meta, {:epoch, lease}},
                 deadline
               ),
             :ok <- RexEx.connection_call(client, {:activate_subscription, ref, seq}, deadline),
             {:ok, _remaining} <- Request.authorize(ticket, self(), deadline) do
          {:ok, ref, %{client_id: id, view: view, event_seq: seq}}
        end

      case result do
        {:ok, _ref, _snapshot} ->
          result

        {:error, reason} ->
          cancel(ref, ticket)
          if reason == :expired, do: Error.result(:timeout), else: result
      end
    end
  end

  def subscribe_session(_client, _session_id, _opts), do: Error.result(:invalid_session_id)

  @doc "Acknowledges `count` of the calling process's outstanding deliveries in FIFO order."
  @spec ack(RexEx.client(), subscription(), pos_integer()) :: :ok | {:error, Error.t()}
  def ack(client, ref, count \\ 1)

  def ack(client, ref, count) when is_reference(ref) and is_integer(count) and count > 0,
    do: RexEx.connection_call(client, {:ack_subscription, ref, count})

  def ack(_client, _ref, _count), do: Error.result(:invalid_ack)

  @doc "Removes the calling process's subscription and drains its queued deliveries."
  @spec unsubscribe(RexEx.client(), subscription()) :: :ok | {:error, Error.t()}
  def unsubscribe(client, ref) when is_reference(ref) do
    case RexEx.connection_call(client, {:unsubscribe, ref}) do
      :ok ->
        drain(ref)

      {:error, %Error{kind: kind}} when kind in [:client_stopped, :busy, :timeout] ->
        _ = Request.cast_unsubscribe(client, ref)
        drain(ref)

      {:error, _error} = error ->
        error
    end
  end

  def unsubscribe(_client, _ref), do: Error.result(:invalid_options)

  @typedoc "An item emitted by `stream/2`."
  @type stream_item ::
          {:snapshot, Sessions.attachment()}
          | {:event, Event.t() | map()}
          | {:gap, Error.t()}
          | {:error, Error.t()}

  @doc """
  Returns a lazy, acknowledged stream of Rex events.

  Subscribes when enumeration begins and unsubscribes when enumeration halts or
  ends. Each delivered event is acknowledged via `ack/3`.

  Options:
  - `:session_id` — subscribes via `subscribe_session/3` and emits
    `{:snapshot, attachment}` before subsequent events.
  - `:credit` and `:buffer` — bounded subscription options (see `subscribe/2`).
  - `:idle_timeout` — maximum wait in milliseconds per delivery (default 5,000).
  - `:decode` — when `true` (default), decodes envelopes into `%RexEx.Event{}`;
    when `false`, yields raw wire envelopes.

  On overflow, wire sequence gap, drop notice, or disconnect, emits a single
  `{:gap, %RexEx.Error{kind: :event_loss}}` item and halts. Callers must
  re-acquire state via a fresh snapshot after a gap.
  """
  @spec stream(RexEx.client(), keyword()) :: Enumerable.t()
  def stream(client, opts \\ []) do
    Stream.resource(
      fn -> init_stream(client, opts, nil) end,
      &next_stream/1,
      &close_stream/1
    )
  end

  @doc false
  def stream_scoped(client, expected_lease, opts) do
    Stream.resource(
      fn -> init_stream(client, opts, expected_lease) end,
      &next_stream/1,
      &close_stream/1
    )
  end

  defp init_stream(client, opts, expected_lease) do
    fields = %{
      session_id: &id/1,
      credit: &(is_integer(&1) and &1 in 1..64),
      buffer: &(is_integer(&1) and &1 in 0..256),
      idle_timeout: &Config.valid_timeout?/1,
      decode: &is_boolean/1
    }

    with {:ok, params} <- Domain.params(opts, fields) do
      sub_opts =
        opts
        |> Keyword.take([:credit, :buffer])

      timeout = Map.get(params, "idle_timeout", 5_000)
      decode = Map.get(params, "decode", true)

      case Map.get(params, "session_id") do
        nil ->
          ticket = Request.ticket()

          with {:ok, deadline} <- Request.deadline(client),
               {:ok, ref, lease} <- subscribe_scope(client, :all, sub_opts, deadline, ticket),
               :ok <- check_expected_lease(client, lease, expected_lease, ref, ticket) do
            {:active, client, ref, ticket, timeout, decode, nil}
          else
            {:error, _error} = error -> {:emit_and_halt, error}
          end

        session_id ->
          ticket = Request.ticket()

          case subscribe_session_with_ticket(client, session_id, sub_opts, ticket, expected_lease) do
            {:ok, ref, attachment} ->
              {:active, client, ref, ticket, timeout, decode, {:snapshot, attachment}}

            {:error, _error} = error ->
              {:emit_and_halt, error}
          end
      end
    else
      {:error, _error} = error -> {:emit_and_halt, error}
    end
  end

  defp check_expected_lease(_client, _lease, nil, _ref, _ticket), do: :ok
  defp check_expected_lease(_client, lease, lease, _ref, _ticket), do: :ok

  defp check_expected_lease(client, _lease, _expected, ref, ticket) do
    teardown_stream(client, ref, ticket)
    Error.result(:connection_changed)
  end

  defp subscribe_session_with_ticket(client, session_id, opts, ticket, expected_lease) do
    with {:ok, deadline} <- Request.deadline(client),
         {:ok, ref, lease} <-
           subscribe_scope(client, {:session, session_id}, opts, deadline, ticket),
         :ok <- check_expected_lease(client, lease, expected_lease, ref, ticket) do
      result =
        with {:ok, %{payload: %{"client_id" => id, "view" => view}, seq: seq}} <-
               RexEx.connection_call(
                 client,
                 {:attach, session_id, :meta, {:epoch, lease}},
                 deadline
               ),
             :ok <- RexEx.connection_call(client, {:activate_subscription, ref, seq}, deadline),
             {:ok, _remaining} <- Request.authorize(ticket, self(), deadline) do
          {:ok, ref, %{client_id: id, view: view, event_seq: seq}}
        end

      case result do
        {:ok, _ref, _snapshot} ->
          result

        {:error, reason} ->
          cancel(ref, ticket)
          if reason == :expired, do: Error.result(:timeout), else: result
      end
    end
  end

  defp next_stream({:active, client, ref, ticket, timeout, decode, {:snapshot, attachment}}) do
    {[{:snapshot, attachment}], {:active, client, ref, ticket, timeout, decode, nil}}
  end

  defp next_stream({:active, client, ref, ticket, timeout, decode, nil} = state) do
    receive do
      {:rex_ex, ^ref, {:event, envelope}} ->
        ack_result = ack(client, ref)

        decoded =
          if decode do
            case Event.from_envelope(envelope) do
              {:ok, event} -> {:ok, {:event, event}}
              {:error, _error} = error -> error
            end
          else
            {:ok, {:event, envelope}}
          end

        case {decoded, ack_result} do
          {{:error, _error} = error, _ack} ->
            teardown_stream(client, ref, ticket)
            {[error], :finished}

          {{:ok, item}, :ok} ->
            {[item], state}

          {{:ok, item}, {:error, %Error{kind: :subscription_lost}}} ->
            # Leave state active so a queued {:event_loss} error in the mailbox can be emitted next.
            {[item], state}

          {{:ok, item}, {:error, _ack_err} = error} ->
            teardown_stream(client, ref, ticket)
            {[item], {:emit_and_halt, error}}
        end

      {:rex_ex, ^ref, {:error, %Error{kind: :event_loss} = error}} ->
        teardown_stream(client, ref, ticket)
        {[{:gap, error}], :finished}

      {:rex_ex, ^ref, {:error, _error} = error} ->
        teardown_stream(client, ref, ticket)
        {[error], :finished}
    after
      timeout ->
        teardown_stream(client, ref, ticket)
        {[Error.result(:stream_timeout)], :finished}
    end
  end

  defp next_stream({:emit_and_halt, item}), do: {[item], :finished}
  defp next_stream(:finished), do: {:halt, :finished}

  defp close_stream({:active, client, ref, ticket, _timeout, _decode, _pending}) do
    teardown_stream(client, ref, ticket)
  end

  defp close_stream(_other), do: :ok

  defp teardown_stream(client, ref, ticket) do
    Request.cancel(ticket)
    _ = unsubscribe(client, ref)
    :ok
  end

  @doc false
  # Reports only the session's destruction and its block closures. Suits an owner
  # that must subscribe before it knows the ID of the block it is creating.
  def closures(client, session_id, deadline) when id(session_id),
    do: subscribe_scope(client, {:closures, session_id}, [], deadline)

  @doc false
  def target_lifecycle(client, %Target{session_id: sid, block_id: bid}, deadline, ticket)
      when id(sid) and id(bid),
      do: subscribe_scope(client, {:target, sid, bid}, [], deadline, ticket)

  def target_lifecycle(_client, _target, _deadline, _ticket), do: Error.result(:invalid_target)

  @doc false
  def cancel(ref, ticket) do
    Request.cancel(ticket)
    drain(ref)
  end

  defp subscribe_scope(client, scope, opts, deadline, ticket \\ nil) do
    with {:ok, params} <- Domain.subscription_options(opts) do
      priming = match?({:session, _}, scope)
      authorization = ticket || Request.ticket()

      RexEx.connection_call(
        client,
        {:subscribe, scope, Map.get(params, "credit", 8), Map.get(params, "buffer", 32), priming,
         authorization},
        deadline,
        authorization
      )
    end
  end

  defp drain(ref) do
    receive do
      {:rex_ex, ^ref, _delivery} -> drain(ref)
    after
      0 -> :ok
    end
  end
end
