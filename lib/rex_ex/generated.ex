defmodule RexEx.Generated do
  @moduledoc false

  alias RexEx.{Domain, Error, Request, Target}
  alias RexEx.Schema.Validator

  def reviewed(client, method, args, target \\ nil),
    do: reviewed_call(client, method, args, target, :raw)

  def reviewed_meta(client, method, args, target \\ nil),
    do: reviewed_call(client, method, args, target, :meta)

  defp reviewed_call(client, method, args, target, mode) do
    with {:ok, deadline} <- Request.deadline(client),
         {:ok, %{revision: revision}, lease} <- RexEx.connection_call(client, :contract, deadline) do
      call(client, module_for(revision), lease, method, args, target, deadline, mode)
    end
  end

  def invoke(client, module, method, args, target) do
    with {:ok, deadline} <- Request.deadline(client),
         {:ok, %{revision: revision}, lease} <- RexEx.connection_call(client, :contract, deadline),
         true <- module_for(revision) == module do
      call(client, module, lease, method, args, target, deadline, :raw)
    else
      false -> Error.result(:unsupported_revision)
      {:error, _error} = error -> error
    end
  end

  defp call(client, module, lease, method, args, target, deadline, mode)
       when is_map(args) and not is_struct(args) do
    with {:ok, %{"args" => schema, "kind" => kind}} <- module.binding(method),
         :ok <- Validator.validate(schema, args),
         :ok <- target_guard(client, lease, target, deadline) do
      case routed(client, lease, method, kind, args, target, deadline, mode) do
        {:error, %Error{kind: :server, reason: %{"code" => code}} = error}
        when code in ["method_not_found", "revision_too_low"] ->
          {:error, %{error | kind: :unsupported_capability}}

        result ->
          result
      end
    else
      :error -> Error.result(:unsupported_capability, method)
      {:error, _error} = error -> error
    end
  end

  defp call(_client, _module, _lease, _method, _args, _target, _deadline, _mode),
    do: Error.result(:invalid_payload)

  def module_for(30), do: RexEx.Generated.Revision30
  def module_for(31), do: RexEx.Generated.Revision31

  defp target_guard(_client, _lease, nil, _deadline), do: :ok

  defp target_guard(client, lease, target, deadline) do
    case Target.options(client, target, deadline) do
      {:ok, [epoch: ^lease, deadline: ^deadline]} -> :ok
      {:ok, _other} -> Error.result(:connection_changed)
      {:error, _error} = error -> error
    end
  end

  defp routed(
         client,
         lease,
         method,
         "block",
         args,
         %Target{session_id: sid, block_id: bid},
         deadline,
         mode
       )
       when is_binary(sid) and sid != "" and is_binary(bid) and bid != "" do
    Domain.attached(client, sid, method, %{"block_id" => bid, "args" => args},
      epoch: lease,
      deadline: deadline,
      mode: mode
    )
  end

  defp routed(
         client,
         lease,
         method,
         "session",
         %{"session_id" => sid} = args,
         _target,
         deadline,
         mode
       )
       when is_binary(sid) and sid != "" do
    Domain.attached(client, sid, method, args, epoch: lease, deadline: deadline, mode: mode)
  end

  defp routed(client, lease, method, "control", args, nil, deadline, mode),
    do: RexEx.connection_call(client, {:rpc, method, args, nil, mode, {:epoch, lease}}, deadline)

  defp routed(_client, _lease, _method, _kind, _args, _target, _deadline, _mode),
    do: Error.result(:invalid_target)
end
