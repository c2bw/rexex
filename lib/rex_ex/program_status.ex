defmodule RexEx.ProgramStatus do
  @moduledoc """
  Typed representation and reducer for Rex Program Status Protocol records.

  Programs inside a Rex terminal report structured status records via OSC 7501.
  Use `list/2` or `index/2` to fetch the current snapshot from
  `com.superlogical.terminal.program_status`, and fold
  `program_status_changed` / `program_status_removed` `%RexEx.Event{}` values
  with `apply_event/2`.
  """

  alias RexEx.{Domain, Error, Event, Target, Terminals}

  @enforce_keys [:id, :state, :updated_at, :raw]
  defstruct [
    :id,
    :state,
    :updated_at,
    :app,
    :effective_app,
    :kind,
    :msg,
    :title,
    :progress,
    :owner,
    :raw
  ]

  @type state :: :idle | :working | :done | :blocked | :error
  @type kind :: :permission | :question | :auth
  @type owner :: %{pid: integer(), name: String.t()}

  @type t :: %__MODULE__{
          id: String.t(),
          state: state(),
          updated_at: String.t(),
          app: String.t() | nil,
          effective_app: String.t() | nil,
          kind: kind() | nil,
          msg: String.t() | nil,
          title: String.t() | nil,
          progress: non_neg_integer() | nil,
          owner: owner() | nil,
          raw: map()
        }

  @doc "Reads and decodes all current Program Status records for `target`."
  @spec list(RexEx.client(), Target.t()) :: {:ok, [t()]} | {:error, Error.t()}
  def list(client, target) do
    with {:ok, %{"records" => records}} when is_list(records) <-
           Terminals.program_status(client, target) do
      decode_list(records, [])
    else
      {:ok, _invalid} -> Domain.invalid_response()
      {:error, _error} = error -> error
    end
  end

  @doc """
  Reads current Program Status records indexed by record ID (`""` for the root
  record), ready to update with `apply_event/2`.
  """
  @spec index(RexEx.client(), Target.t()) ::
          {:ok, %{optional(String.t()) => t()}} | {:error, Error.t()}
  def index(client, target) do
    with {:ok, records} <- list(client, target) do
      {:ok, Map.new(records, &{&1.id, &1})}
    end
  end

  @doc """
  Decodes a single wire Program Status record map.

  Per the Rex schema, unknown `"state"` strings normalize to `:idle` and
  unknown `"kind"` strings normalize to `nil`. Original wire values remain in
  `:raw`.
  """
  @spec from_map(map(), String.t() | nil) :: {:ok, t()} | {:error, Error.t()}
  def from_map(raw, explicit_id \\ nil)

  def from_map(%{"state" => state, "updated_at" => updated_at} = raw, explicit_id)
      when is_binary(state) and is_binary(updated_at) do
    with {:ok, id} <- parse_id(raw, explicit_id),
         {:ok, owner} <- parse_owner(Map.get(raw, "owner")),
         {:ok, progress} <- parse_progress(Map.get(raw, "progress")),
         {:ok, app} <- optional_string(raw, "app"),
         {:ok, effective_app} <- optional_string(raw, "effective_app"),
         {:ok, msg} <- optional_string(raw, "msg"),
         {:ok, title} <- optional_string(raw, "title"),
         {:ok, kind} <- parse_kind(Map.get(raw, "kind")) do
      {:ok,
       %__MODULE__{
         id: id,
         state: parse_state(state),
         updated_at: updated_at,
         app: app,
         effective_app: effective_app,
         kind: kind,
         msg: msg,
         title: title,
         progress: progress,
         owner: owner,
         raw: raw
       }}
    end
  end

  def from_map(_invalid, _explicit_id), do: Domain.invalid_response()

  @doc """
  Applies a `%RexEx.Event{}` to an indexed Program Status map.

  Handles `program_status_changed` and `program_status_removed` block events.
  Unrelated events leave the map unchanged.
  """
  @spec apply_event(%{optional(String.t()) => t()}, Event.t()) ::
          {:ok, %{optional(String.t()) => t()}} | {:error, Error.t()}
  def apply_event(
        records,
        %Event{
          block_event: "program_status_changed",
          payload: %{"id" => id, "record" => record_map}
        }
      )
      when is_map(records) and is_binary(id) and is_map(record_map) do
    with {:ok, record} <- from_map(record_map, id) do
      {:ok, Map.put(records, record.id, record)}
    end
  end

  def apply_event(
        records,
        %Event{
          block_event: "program_status_removed",
          payload: %{"ids" => ids}
        }
      )
      when is_map(records) and is_list(ids) do
    if Enum.all?(ids, &is_binary/1) do
      {:ok, Map.drop(records, ids)}
    else
      Domain.invalid_response()
    end
  end

  def apply_event(records, %Event{block_event: name})
      when is_map(records) and name in ["program_status_changed", "program_status_removed"] do
    Domain.invalid_response()
  end

  def apply_event(records, %Event{}) when is_map(records), do: {:ok, records}
  def apply_event(_records, _event), do: Error.result(:invalid_input)

  defp decode_list([], acc), do: {:ok, Enum.reverse(acc)}

  defp decode_list([item | rest], acc) when is_map(item) do
    with {:ok, record} <- from_map(item) do
      decode_list(rest, [record | acc])
    end
  end

  defp decode_list(_invalid, _acc), do: Domain.invalid_response()

  defp parse_id(_raw, id) when is_binary(id), do: {:ok, id}

  defp parse_id(raw, nil) do
    case Map.get(raw, "id") do
      nil -> {:ok, ""}
      id when is_binary(id) -> {:ok, id}
      _other -> Domain.invalid_response()
    end
  end

  defp parse_id(_raw, _other), do: Domain.invalid_response()

  defp parse_state("idle"), do: :idle
  defp parse_state("working"), do: :working
  defp parse_state("done"), do: :done
  defp parse_state("blocked"), do: :blocked
  defp parse_state("error"), do: :error
  defp parse_state(_unknown), do: :idle

  defp parse_kind(nil), do: {:ok, nil}
  defp parse_kind("permission"), do: {:ok, :permission}
  defp parse_kind("question"), do: {:ok, :question}
  defp parse_kind("auth"), do: {:ok, :auth}
  defp parse_kind(other) when is_binary(other), do: {:ok, nil}
  defp parse_kind(_invalid), do: Domain.invalid_response()

  defp parse_progress(nil), do: {:ok, nil}
  defp parse_progress(n) when is_integer(n) and n in 0..255, do: {:ok, n}
  defp parse_progress(_invalid), do: Domain.invalid_response()

  defp parse_owner(nil), do: {:ok, nil}

  defp parse_owner(%{"pid" => pid, "name" => name}) when is_integer(pid) and is_binary(name),
    do: {:ok, %{pid: pid, name: name}}

  defp parse_owner(_invalid), do: Domain.invalid_response()

  defp optional_string(map, key) do
    case Map.get(map, key) do
      nil -> {:ok, nil}
      value when is_binary(value) -> {:ok, value}
      _invalid -> Domain.invalid_response()
    end
  end
end
