defmodule RexEx.Domain do
  @moduledoc false

  alias RexEx.{Error, Request}

  defguard id(value) when is_binary(value) and byte_size(value) > 0
  defguard ratio(value) when is_number(value) and value > 0 and value < 1

  def attached(client, session_id, method, params, opts \\ []) when id(session_id) do
    guard = Keyword.get(opts, :epoch)
    guard = if guard, do: {:epoch, guard}

    with {:ok, deadline} <- operation_deadline(client, opts),
         {:ok, lease} <-
           RexEx.connection_call(client, {:attach, session_id, :ensure, guard}, deadline) do
      mode = Keyword.get(opts, :mode, :raw)
      params = Map.put(params, "session_id", session_id)

      RexEx.connection_call(
        client,
        {:rpc, method, params, nil, mode, {:attached, lease, session_id}},
        deadline,
        Keyword.get(opts, :authorization)
      )
    else
      {:error, %Error{} = error} ->
        {:error, %{error | outcome: :not_sent}}
    end
  end

  defp operation_deadline(client, opts) do
    case Keyword.get(opts, :deadline) do
      nil -> Request.deadline(client, Keyword.get(opts, :timeout))
      deadline -> {:ok, deadline}
    end
  end

  def params(opts, fields) do
    if Keyword.keyword?(opts) and length(opts) == length(Keyword.keys(opts) |> Enum.uniq()) and
         Enum.all?(opts, fn {key, value} ->
           case fields do
             %{^key => check} -> check.(value)
             _unknown -> false
           end
         end) do
      {:ok, Map.new(opts, fn {key, value} -> {Atom.to_string(key), value} end)}
    else
      Error.result(:invalid_options)
    end
  end

  def subscription_options(opts) do
    params(opts, %{
      credit: &(is_integer(&1) and &1 in 1..64),
      buffer: &(is_integer(&1) and &1 in 0..256)
    })
  end

  def string(value), do: is_binary(value) and String.valid?(value)
  def object(value), do: is_map(value) and not is_struct(value)
  def strings(values), do: is_list(values) and Enum.all?(values, &string/1)
  def nonnegative(value), do: is_integer(value) and value >= 0

  def result_map({:ok, %{} = value}), do: {:ok, value}
  def result_map({:ok, _other}), do: invalid_response()
  def result_map({:error, _error} = error), do: error

  def unit({:ok, %{} = value}) when map_size(value) == 0, do: :ok
  def unit({:ok, _other}), do: invalid_response()
  def unit({:error, _error} = error), do: error

  def revision({:ok, %{"revision" => value}}) when is_integer(value) and value >= 0,
    do: {:ok, value}

  def revision({:ok, _other}), do: invalid_response()
  def revision({:error, _error} = error), do: error

  def invalid_response, do: Error.result(:invalid_response, nil, :server_replied)
end
