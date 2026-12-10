defmodule RexEx.Event do
  @moduledoc """
  Typed representation of a Rex control event envelope.

  Preserves wire event names and identifiers as strings without creating dynamic
  atoms, and retains the original wire envelope in `:raw`.
  """

  alias RexEx.{Domain, Error, Target}

  @enforce_keys [:seq, :type, :payload, :raw]
  defstruct [
    :seq,
    :type,
    :session_id,
    :block_id,
    :session_event,
    :creator_name,
    :block_event,
    :payload,
    :raw
  ]

  @type t :: %__MODULE__{
          seq: non_neg_integer(),
          type: String.t(),
          session_id: String.t() | nil,
          block_id: String.t() | nil,
          session_event: String.t() | nil,
          creator_name: String.t() | nil,
          block_event: String.t() | nil,
          payload: map(),
          raw: map()
        }

  @doc "Decodes a Rex wire event envelope into a `%RexEx.Event{}`."
  @spec from_envelope(map()) :: {:ok, t()} | {:error, Error.t()}
  def from_envelope(
        %{"type" => "event", "seq" => seq, "payload" => %{"type" => type} = body} = raw
      )
      when is_integer(seq) and seq >= 0 and is_binary(type) and byte_size(type) > 0 do
    top_payload = map_or_empty(Map.get(body, "payload"))
    decode_body(seq, type, top_payload, raw)
  end

  def from_envelope(_invalid), do: Error.result(:invalid_event, nil, :server_replied)

  @doc "Returns true when the event is scoped to `session_id`."
  @spec matches_session?(t(), String.t()) :: boolean()
  def matches_session?(%__MODULE__{session_id: sid}, sid) when is_binary(sid), do: true
  def matches_session?(_event, _session_id), do: false

  @doc "Returns true when the event is scoped to `target`'s session and block."
  @spec matches_target?(t(), Target.t()) :: boolean()
  def matches_target?(
        %__MODULE__{session_id: sid, block_id: bid},
        %Target{session_id: sid, block_id: bid}
      )
      when is_binary(sid) and is_binary(bid),
      do: true

  def matches_target?(_event, _target), do: false

  defp decode_body(
         seq,
         "session_event",
         %{"session_id" => sid, "event" => %{"type" => se_type} = se} = top_payload,
         raw
       )
       when is_binary(sid) and byte_size(sid) > 0 and is_binary(se_type) and
              byte_size(se_type) > 0 do
    se_payload = map_or_empty(Map.get(se, "payload"))
    decode_session_event(seq, sid, se_type, se_payload, top_payload, raw)
  end

  defp decode_body(seq, type, top_payload, raw) do
    {:ok,
     %__MODULE__{
       seq: seq,
       type: type,
       session_id: extract_session_id(top_payload),
       block_id: extract_string(top_payload, "block_id"),
       payload: top_payload,
       raw: raw
     }}
  end

  defp decode_session_event(
         seq,
         sid,
         "block_event",
         %{"block_id" => bid, "name" => name} = se_payload,
         _top_payload,
         raw
       )
       when is_binary(bid) and byte_size(bid) > 0 and is_binary(name) and byte_size(name) > 0 do
    {:ok,
     %__MODULE__{
       seq: seq,
       type: "session_event",
       session_id: sid,
       block_id: bid,
       session_event: "block_event",
       creator_name: extract_string(se_payload, "creator_name"),
       block_event: name,
       payload: map_or_empty(Map.get(se_payload, "payload")),
       raw: raw
     }}
  end

  defp decode_session_event(seq, sid, se_type, se_payload, _top_payload, raw) do
    {:ok,
     %__MODULE__{
       seq: seq,
       type: "session_event",
       session_id: sid,
       block_id: extract_string(se_payload, "block_id"),
       session_event: se_type,
       payload: se_payload,
       raw: raw
     }}
  end

  defp extract_session_id(%{"session_id" => sid}) when is_binary(sid) and byte_size(sid) > 0,
    do: sid

  defp extract_session_id(%{"session" => %{"session_id" => sid}})
       when is_binary(sid) and byte_size(sid) > 0,
       do: sid

  defp extract_session_id(_payload), do: nil

  defp extract_string(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) and byte_size(value) > 0 -> value
      _other -> nil
    end
  end

  defp map_or_empty(value) do
    if Domain.object(value), do: value, else: %{}
  end
end
