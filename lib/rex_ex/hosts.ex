defmodule RexEx.Hosts do
  @moduledoc "Read-only discovery of the host entries configured on a Rex server."

  alias RexEx.{Domain, Error, Generated}

  @doc "Returns configured hosts and their catalog hash, with any server diagnostics."
  @spec list(RexEx.client()) :: {:ok, map()} | {:error, Error.t()}
  def list(client) do
    case Generated.reviewed(client, "hosts.list", %{}) do
      {:ok, %{"hosts" => hosts, "hash" => hash} = result}
      when is_list(hosts) and is_binary(hash) ->
        if Enum.all?(hosts, &valid_host?/1),
          do: {:ok, result},
          else: Domain.invalid_response()

      {:ok, _invalid} ->
        Domain.invalid_response()

      {:error, _error} = error ->
        error
    end
  end

  defp valid_host?(%{"label" => label, "endpoints" => endpoints}) when is_binary(label),
    do: is_nil(endpoints) or Domain.strings(endpoints)

  defp valid_host?(_other), do: false
end
