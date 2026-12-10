defmodule RexEx.Capabilities do
  @moduledoc """
  Wire negotiation and native method discovery for one control epoch.

  Rex 1.0.1 returns the same server catalog when revision 30 or 31 is
  selected. For an older negotiated revision, treat a catalog entry as
  documentation for the server and verify individual operations separately.
  """

  alias RexEx.{Error, Request}

  @enforce_keys [:revision, :server_range, :epoch, :features]
  defstruct [
    :revision,
    :server_range,
    :epoch,
    :features,
    :identity,
    introspection: :unavailable,
    methods: %{},
    block_creators: %{},
    data_subprotocols: :unknown
  ]

  @type t :: %__MODULE__{
          revision: pos_integer(),
          server_range: {non_neg_integer(), non_neg_integer() | nil},
          epoch: pos_integer(),
          identity: %{instance_id: String.t(), host_id: String.t() | nil} | nil,
          features: [String.t()],
          introspection: :negotiated_catalog | :server_catalog | :unavailable,
          methods: %{String.t() => map()},
          block_creators: %{String.t() => map()},
          data_subprotocols: :unknown | [String.t()]
        }

  @doc "Returns whether the method is advertised by the catalog for the negotiated revision."
  @spec availability(t(), String.t()) :: :supported | :unsupported | :unknown
  def availability(%__MODULE__{introspection: :negotiated_catalog, methods: methods}, method) do
    if Map.has_key?(methods, method), do: :supported, else: :unsupported
  end

  def availability(%__MODULE__{}, _method), do: :unknown

  @doc "Returns true when the available evidence identifies support for the method."
  @spec supports?(t(), String.t()) :: boolean()
  def supports?(capabilities, method), do: availability(capabilities, method) == :supported

  @doc false
  def discover(client) do
    with {:ok, deadline} <- Request.deadline(client),
         {:ok, contract, {_pid, epoch} = lease} <-
           RexEx.connection_call(client, :contract, deadline),
         {:ok, identity} <- identity(client, lease, deadline) do
      base = %__MODULE__{
        revision: contract.revision,
        server_range: {contract.server_min, contract.server_max},
        epoch: epoch,
        features: contract.features,
        identity: identity
      }

      case live_call(client, lease, "help.all", deadline) do
        {:ok, help} ->
          with {:ok, methods, creators} <- catalog(help) do
            scope =
              if contract.revision == contract.server_max,
                do: :negotiated_catalog,
                else: :server_catalog

            {:ok, %{base | introspection: scope, methods: methods, block_creators: creators}}
          end

        {:error, %Error{kind: :server}} ->
          {:ok, base}

        {:error, _error} = error ->
          error
      end
    end
  end

  @doc false
  def catalog(%{"methods" => methods, "block_types" => creators})
      when is_list(methods) and is_list(creators) and length(methods) <= 2_048 and
             length(creators) <= 256 do
    with {:ok, grouped} <- index(creators, &creator_name/1),
         {:ok, block_index} <- creator_methods(creators, %{}),
         {:ok, all} <- index(methods, &method_name/1, block_index) do
      {:ok, all, grouped}
    end
  end

  def catalog(_help), do: invalid()

  defp identity(client, lease, deadline) do
    case live_call(client, lease, "server.status", deadline) do
      {:ok, %{"instance_id" => instance} = status} when is_binary(instance) ->
        {:ok, %{instance_id: instance, host_id: status["host_id"]}}

      {:ok, _result} ->
        invalid()

      {:error, %Error{kind: :server}} ->
        {:ok, nil}

      {:error, _error} = error ->
        error
    end
  end

  defp live_call(client, lease, method, deadline),
    do: RexEx.connection_call(client, {:rpc, method, nil, nil, :raw, {:epoch, lease}}, deadline)

  defp creator_methods([], acc), do: {:ok, acc}

  defp creator_methods([%{"methods" => methods} | rest], acc)
       when is_list(methods) and length(methods) <= 512 do
    with {:ok, acc} <- index(methods, &block_name/1, acc), do: creator_methods(rest, acc)
  end

  defp creator_methods(_creators, _acc), do: invalid()

  defp index(entries, key, acc \\ %{}) do
    Enum.reduce_while(entries, {:ok, acc}, fn entry, {:ok, acc} ->
      case key.(entry) do
        name when is_binary(name) and byte_size(name) in 1..256 ->
          if Map.has_key?(acc, name),
            do: {:halt, invalid()},
            else: {:cont, {:ok, Map.put(acc, name, entry)}}

        _invalid ->
          {:halt, invalid()}
      end
    end)
  end

  defp creator_name(%{"creator" => name}), do: name
  defp creator_name(_other), do: nil
  defp method_name(%{"name" => name}), do: name
  defp method_name(_other), do: nil
  defp block_name(%{"invoke" => %{"method" => name}}), do: name
  defp block_name(_other), do: nil

  defp invalid, do: Error.result(:incompatible_schema, :help_catalog, :server_replied)
end
