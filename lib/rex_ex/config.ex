defmodule RexEx.Config do
  @moduledoc false

  alias RexEx.{Endpoint, Error, Platform, Protocol}

  @defaults [
    timeout: 10_000,
    api_revision: :auto,
    resume: false,
    telemetry: false,
    scope_targets: true,
    connect_timeout: 5_000,
    reconnect_min: 100,
    reconnect_max: 5_000,
    max_pending: 128,
    max_queued: 128,
    transport: RexEx.Control
  ]
  @max_timeout 4_294_967_295

  def new(opts) do
    with true <- Keyword.keyword?(opts),
         [] <- Keyword.keys(opts) -- ([:socket, :endpoint] ++ Keyword.keys(@defaults)),
         config = Map.new(Keyword.merge(@defaults, opts)),
         true <-
           Enum.all?(
             [
               config.timeout,
               config.connect_timeout,
               config.reconnect_min,
               config.reconnect_max,
               config.max_queued,
               config.max_pending
             ],
             &valid_timeout?/1
           ),
         true <-
           config.max_queued <= 4_096 and config.reconnect_min <= config.reconnect_max and
             is_boolean(config.resume) and
             is_boolean(config.telemetry) and is_boolean(config.scope_targets),
         :ok <- RexEx.Instrumentation.available(config.telemetry),
         {:ok, range} <- Protocol.revision_range(config.api_revision),
         {:ok, endpoint} <- endpoint(Keyword.fetch(opts, :socket), Keyword.fetch(opts, :endpoint)),
         :ok <- resume_policy(endpoint, config.resume) do
      {:ok,
       Map.merge(config, %{socket: endpoint.path, endpoint: endpoint, revision_range: range})}
    else
      {:error, _error} = error -> error
      _invalid -> Error.result(:invalid_options)
    end
  end

  def valid_timeout?(n), do: is_integer(n) and n > 0 and n <= @max_timeout

  defp endpoint({:ok, path}, :error), do: Endpoint.unix(path)
  defp endpoint(:error, {:ok, endpoint}), do: Endpoint.validate(endpoint)
  defp endpoint({:ok, _path}, {:ok, _endpoint}), do: Error.result(:invalid_options)

  defp endpoint(:error, :error) do
    case System.get_env("REX_SERVER") do
      nil -> default_endpoint()
      endpoint -> Endpoint.parse(endpoint)
    end
  end

  defp default_endpoint do
    case Platform.default_socket() do
      {:ok, path} -> Endpoint.unix(path)
      {:error, _reason} -> Error.result(:socket_required)
    end
  end

  defp resume_policy(%{kind: :bridge}, true),
    do: Error.result(:unsupported_capability, :bridge_resume)

  defp resume_policy(_endpoint, _resume), do: :ok
end
