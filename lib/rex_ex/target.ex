defmodule RexEx.Target do
  @moduledoc """
  The session and block IDs identifying a Rex block.

  Targets returned by the SDK carry their originating client and epoch.
  After a disconnect, rediscover the target and bind it to the new epoch.
  """

  alias RexEx.{Error, Request}

  @enforce_keys [:session_id, :block_id]
  defstruct [:session_id, :block_id, :scope]

  @opaque scope :: {RexEx.client(), {pid(), pos_integer()}}
  @type t :: %__MODULE__{session_id: String.t(), block_id: String.t(), scope: scope() | nil}

  @doc "Binds previously discovered IDs to the current client and control epoch."
  @spec bind(RexEx.client(), String.t(), String.t()) :: {:ok, t()} | {:error, Error.t()}
  def bind(client, sid, bid) when is_binary(sid) and sid != "" and is_binary(bid) and bid != "" do
    with {:ok, _scoped, lease} <- RexEx.connection_call(client, :target_scope) do
      {:ok, %__MODULE__{session_id: sid, block_id: bid, scope: {client, lease}}}
    end
  end

  def bind(_client, _sid, _bid), do: Error.result(:invalid_target)

  @doc false
  def scope(client, %{lease: lease}), do: {client, lease}
  def scope(_client, _metadata), do: nil

  @doc false
  def options(client, target, deadline \\ nil) do
    with {:ok, deadline} <- deadline(client, deadline),
         {:ok, lease} <- checked_lease(client, target, deadline) do
      {:ok, [epoch: lease, deadline: deadline]}
    end
  end

  defp deadline(client, nil), do: Request.deadline(client)
  defp deadline(_client, deadline), do: {:ok, deadline}

  defp checked_lease(client, %__MODULE__{scope: {client, {connection, epoch} = lease}}, _deadline)
       when is_pid(connection) and is_integer(epoch) and epoch > 0,
       do: {:ok, lease}

  defp checked_lease(client, %__MODULE__{scope: {client, _invalid}}, _deadline),
    do: Error.result(:invalid_target)

  defp checked_lease(_client, %__MODULE__{scope: {_other, _lease}}, _deadline),
    do: Error.result(:foreign_target)

  defp checked_lease(client, %__MODULE__{scope: nil}, deadline) do
    case RexEx.connection_call(client, :target_scope, deadline) do
      {:ok, false, lease} -> {:ok, lease}
      {:ok, true, _lease} -> Error.result(:unscoped_target)
      {:error, _error} = error -> error
    end
  end

  defp checked_lease(_client, _target, _deadline), do: Error.result(:invalid_target)
end
