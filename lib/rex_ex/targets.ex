defmodule RexEx.Targets do
  @moduledoc "Resolves and completes Rex session, window, block, and client names."

  alias RexEx.{Domain, Error, Generated, Target}

  @type kind :: :session | :window | :block | :client
  @type match :: %{required(:raw) => map(), optional(:target) => Target.t()}

  @doc """
  Resolves queries in order. Each result preserves Rex's status, candidates and
  descriptive fields in `:raw`. A resolved block also includes a scoped
  `:target` suitable for subsequent SDK operations.

  Options are `:session` and `:window` to limit the search. Scope is unavailable
  for session lookups. Window scope applies only to block lookups. Use
  `[:client]` for client lookups.
  """
  @spec resolve(RexEx.client(), [kind()], [String.t()], keyword()) ::
          {:ok, [match()]} | {:error, Error.t()}
  def resolve(client, kinds, queries, opts \\ []) do
    with :ok <- validate_queries(queries),
         {:ok, args} <- arguments(kinds, opts),
         {:ok, %{payload: %{"results" => results}} = meta} <-
           Generated.reviewed_meta(client, "target.resolve", Map.put(args, "queries", queries)),
         true <- is_list(results) and Enum.map(results, &query_from/1) == queries,
         true <- Enum.all?(results, &valid_resolution?/1) do
      scope = Target.scope(client, meta)
      {:ok, Enum.map(results, &resolution(&1, scope))}
    else
      {:error, _error} = error ->
        error

      {:ok, _malformed} ->
        Domain.invalid_response()

      false ->
        Domain.invalid_response()
    end
  end

  @doc "Completes a prefix with the same kinds and scope options as `resolve/4`."
  @spec complete(RexEx.client(), [kind()], String.t(), keyword()) ::
          {:ok, [match()]} | {:error, Error.t()}
  def complete(client, kinds, prefix, opts \\ []) do
    with :ok <- validate_prefix(prefix),
         {:ok, args} <- arguments(kinds, opts),
         {:ok, %{payload: %{"completions" => results}} = meta} when is_list(results) <-
           Generated.reviewed_meta(client, "target.complete", Map.put(args, "prefix", prefix)) do
      if Enum.all?(results, &valid_completion?/1),
        do: {:ok, Enum.map(results, &result(&1, Target.scope(client, meta)))},
        else: Domain.invalid_response()
    else
      {:error, _error} = error -> error
      {:ok, _malformed} -> Domain.invalid_response()
    end
  end

  defp validate_queries(queries) do
    if is_list(queries) and queries != [] and Enum.all?(queries, &query?/1),
      do: :ok,
      else: Error.result(:invalid_query)
  end

  defp query?(value), do: Domain.string(value) and not Regex.match?(~r/\p{Cc}/u, value)
  defp validate_prefix(value), do: if(query?(value), do: :ok, else: Error.result(:invalid_query))

  defp arguments(kinds, opts) do
    with true <- is_list(kinds) and kinds != [] and Enum.uniq(kinds) == kinds,
         true <- Enum.all?(kinds, &(&1 in [:session, :window, :block, :client])),
         true <- :client not in kinds or kinds == [:client],
         {:ok, scope} <- Domain.params(opts, %{session: &query?/1, window: &query?/1}),
         true <- map_size(scope) == 0 or :session not in kinds,
         true <- not Map.has_key?(scope, "window") or kinds == [:block] do
      args = %{"kinds" => Enum.map(kinds, &Atom.to_string/1)}
      {:ok, if(map_size(scope) == 0, do: args, else: Map.put(args, "scope", scope))}
    else
      _invalid -> Error.result(:invalid_options)
    end
  end

  defp query_from(%{"query" => query}), do: query
  defp query_from(_other), do: nil

  defp valid_resolution?(%{"status" => "resolved", "target" => target}),
    do: valid_candidate?(target)

  defp valid_resolution?(%{"status" => "resolved"}), do: false
  defp valid_resolution?(%{"status" => status}), do: is_binary(status)
  defp valid_resolution?(_other), do: false

  defp valid_completion?(%{"form" => form, "value" => value, "target" => target})
       when is_binary(form) and is_binary(value),
       do: valid_candidate?(target)

  defp valid_completion?(_other), do: false

  defp valid_candidate?(%{"kind" => "block"} = target),
    do: identifier?(target["session_id"]) and identifier?(target["block_id"])

  defp valid_candidate?(%{"kind" => "window"} = target),
    do: identifier?(target["session_id"]) and identifier?(target["window_id"])

  defp valid_candidate?(%{"kind" => "session"} = target), do: identifier?(target["session_id"])
  defp valid_candidate?(%{"kind" => "client"} = target), do: identifier?(target["client_id"])
  defp valid_candidate?(%{"kind" => kind}), do: is_binary(kind)
  defp valid_candidate?(_other), do: false

  defp identifier?(id), do: is_binary(id) and id != ""

  defp resolution(%{"status" => "resolved"} = raw, scope), do: result(raw, scope)
  defp resolution(raw, _scope), do: %{raw: raw}

  defp result(
         %{"target" => %{"kind" => "block", "session_id" => sid, "block_id" => bid}} = raw,
         scope
       ),
       do: %{raw: raw, target: %Target{session_id: sid, block_id: bid, scope: scope}}

  defp result(raw, _scope), do: %{raw: raw}
end
