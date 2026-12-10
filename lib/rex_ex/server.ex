defmodule RexEx.Server do
  @moduledoc "Server metadata for a connected Rex client."

  alias RexEx.{Domain, Generated, Protocol}

  @doc "Gets the version and build metadata, including `rex_version`, `platform` and `dirty`."
  @spec version(RexEx.client()) :: {:ok, RexEx.version()} | {:error, RexEx.Error.t()}
  def version(client) do
    with {:ok, payload} <- RexEx.call(client, "server.version") do
      if Protocol.valid_version?(payload), do: {:ok, payload}, else: Domain.invalid_response()
    end
  end

  @doc "Gets server status."
  @spec status(RexEx.client()) :: {:ok, map()} | {:error, RexEx.Error.t()}
  def status(client), do: client |> RexEx.call("server.status") |> Domain.result_map()

  @doc "Gets the principal the server identified for this connection."
  @spec whoami(RexEx.client()) :: {:ok, map()} | {:error, RexEx.Error.t()}
  def whoami(client), do: client |> RexEx.call("server.whoami") |> Domain.result_map()
  @doc "Lists block creators and the flavors advertised by this Rex server."
  @spec block_creators(RexEx.client()) :: {:ok, [map()]} | {:error, RexEx.Error.t()}
  def block_creators(client) do
    case Generated.reviewed(client, "block_creator.list", %{}) do
      {:ok, %{"creators" => creators}} when is_list(creators) ->
        if Enum.all?(creators, &match?(%{"name" => name} when is_binary(name), &1)),
          do: {:ok, creators},
          else: Domain.invalid_response()

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  @doc "Discovers native methods and feature flags for the current connection epoch."
  @spec capabilities(RexEx.client()) :: {:ok, RexEx.Capabilities.t()} | {:error, RexEx.Error.t()}
  def capabilities(client), do: RexEx.Capabilities.discover(client)
end
