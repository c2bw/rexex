defmodule RexEx.Protocol do
  @moduledoc false

  @latest_revision 31
  @oldest_revision 30
  @subprotocol "rex.control.v1"
  @version_request_id "1"

  def subprotocol, do: @subprotocol

  def revision_range(:auto), do: {:ok, {@oldest_revision, @latest_revision}}

  def revision_range(revision) when revision in [@oldest_revision, @latest_revision],
    do: {:ok, {revision, revision}}

  def revision_range(_revision), do: RexEx.Error.result(:unsupported_revision)

  def hello({min, max} \\ {@latest_revision, @latest_revision}, token \\ nil) do
    hello = %{
      type: "hello",
      api_revision: max,
      api_min_revision: min,
      client: %{kind: "other", name: "RexEx"}
    }

    hello =
      if token, do: Map.put(hello, :reconnect_token, RexEx.Secret.reveal(token)), else: hello

    JSON.encode!(hello)
  end

  def continuation(%{"client" => %{"id" => id, "reconnect_token" => token} = client})
      when is_binary(id) and byte_size(id) in 1..256 and
             is_binary(token) and byte_size(token) in 1..256 do
    %{id: id, token: RexEx.Secret.wrap(token), resumed: client["resumed"] == true}
  end

  def continuation(_message), do: nil

  def version_request do
    JSON.encode!(%{type: "request", id: @version_request_id, method: "server.version"})
  end

  def request(id, method, params) do
    envelope = %{type: "request", id: id, method: method}
    envelope = if is_nil(params), do: envelope, else: Map.put(envelope, :payload, params)

    # Runs in the connection process. The encoder raises different exceptions for
    # missing implementations, invalid UTF-8 and improper lists, and none of
    # them may take down the other callers sharing the connection.
    try do
      {:ok, JSON.encode!(envelope)}
    rescue
      _unencodable -> {:error, :invalid_json}
    end
  end

  def incoming(%{"type" => "response", "id" => id, "seq" => seq} = envelope)
      when is_binary(id) and byte_size(id) > 0 and is_integer(seq) and seq >= 0 do
    case envelope do
      %{"error" => error} when not is_nil(error) ->
        case error do
          %{"code" => code, "message" => message, "status" => status}
          when is_binary(code) and is_binary(message) and is_integer(status) ->
            {:response, id, seq, RexEx.Error.result(:server, error, :server_replied)}

          _malformed ->
            :invalid
        end

      %{"payload" => payload} ->
        {:response, id, seq, {:ok, payload}}

      _no_payload ->
        :invalid
    end
  end

  def incoming(%{"type" => "event", "seq" => seq, "payload" => %{"type" => name}} = event)
      when is_integer(seq) and seq > 0 and is_binary(name),
      do: {:event, seq, event}

  def incoming(%{"type" => type})
      when is_binary(type) and type not in ["response", "event", "welcome"],
      do: :ignore

  def incoming(_message), do: :invalid

  def welcome(%{"type" => "welcome", "protocol" => @subprotocol} = message, {min, max}) do
    revision = Map.get(message, "api_revision", 0)

    cond do
      is_integer(revision) and (revision < min or revision > max) ->
        {:error, {:unsupported_revision, revision}}

      not is_integer(revision) ->
        {:error, :invalid_welcome}

      true ->
        welcome_contract(message, revision)
    end
  end

  def welcome(_message, _range), do: {:error, :invalid_welcome}

  defp welcome_contract(%{"limits" => %{"max_message_bytes" => limit}} = message, revision)
       when is_integer(limit) and limit >= 65_536 do
    server_min = Map.get(message, "api_min_revision", 0)
    server_max = Map.get(message, "api_server_revision")
    features = Map.get(message, "features") || []

    if is_integer(server_min) and server_min >= 0 and server_min <= revision and
         (is_nil(server_max) or (is_integer(server_max) and server_max >= revision)) and
         is_list(features) and Enum.all?(features, &is_binary/1) do
      {:ok,
       %{
         revision: revision,
         server_min: server_min,
         server_max: server_max,
         features: features,
         message_limit: limit
       }}
    else
      {:error, :invalid_welcome}
    end
  end

  defp welcome_contract(_message, _revision), do: {:error, :invalid_welcome}

  def data_welcome(<<0x81, token::binary-size(16), 0::24, grace::little-32, nonce::little-64>>)
      when nonce > 0,
      do: {:ok, %{channel_nonce: nonce, token: RexEx.Secret.wrap(token), grace: grace}}

  def data_welcome(<<0x82, reason>>), do: {:error, {:data_rejected, reason}}
  def data_welcome(_other), do: {:error, :invalid_data_welcome}

  def version_response(message) do
    case incoming(message) do
      {:response, @version_request_id, _seq, {:ok, payload}} ->
        if valid_version?(payload), do: {:ok, payload}, else: {:error, :invalid_response}

      {:response, @version_request_id, _seq, {:error, %RexEx.Error{reason: error}}} ->
        {:error, {:server_error, error}}

      {:response, _id, _seq, _result} ->
        :skip

      {:event, _seq, _event} ->
        :skip

      :ignore ->
        :skip

      :invalid ->
        {:error, :invalid_response}
    end
  end

  def valid_version?(%{"rex_version" => version, "platform" => platform, "dirty" => dirty}),
    do: is_binary(version) and is_binary(platform) and is_boolean(dirty)

  def valid_version?(_payload), do: false

  def stream_ref(prefix) do
    <<a::32, b::16, c::16, d::16, e::48>> = :crypto.strong_rand_bytes(16)
    c = Bitwise.bor(Bitwise.band(c, 0x0FFF), 0x4000)
    d = Bitwise.bor(Bitwise.band(d, 0x3FFF), 0x8000)

    prefix <>
      Base.encode16(<<a::32>>, case: :lower) <>
      "-" <>
      Base.encode16(<<b::16>>, case: :lower) <>
      "-" <>
      Base.encode16(<<c::16>>, case: :lower) <>
      "-" <>
      Base.encode16(<<d::16>>, case: :lower) <>
      "-" <>
      Base.encode16(<<e::48>>, case: :lower)
  end
end
