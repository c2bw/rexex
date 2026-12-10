defmodule RexEx.Schema do
  @moduledoc "Access to method descriptions with explicit schema provenance."

  alias RexEx.{Capabilities, Error, Server}

  @doc """
  Returns a server catalog entry and its provenance. A server-wide catalog
  entry may describe the newest revision even when the connection selected
  an older revision.
  """
  @spec describe(RexEx.client(), String.t()) :: {:ok, map()} | {:error, Error.t()}
  def describe(client, method) when is_binary(method) do
    with {:ok, capabilities} <- Server.capabilities(client),
         do: describe_from(capabilities, method)
  end

  def describe(_client, _method), do: Error.result(:invalid_request)

  defp describe_from(%{introspection: :unavailable}, _method),
    do: Error.result(:introspection_unavailable)

  defp describe_from(%{methods: methods} = caps, method) do
    case Map.fetch(methods, method) do
      {:ok, schema} ->
        {:ok,
         %{
           schema: schema,
           source: :live,
           scope: caps.introspection,
           revision: caps.revision,
           server_revision: elem(caps.server_range, 1)
         }}

      :error ->
        kind =
          if Capabilities.availability(caps, method) == :unsupported,
            do: :unsupported_capability,
            else: :unknown_capability

        Error.result(kind, method)
    end
  end
end
