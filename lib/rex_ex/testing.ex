defmodule RexEx.Testing do
  @moduledoc """
  Minimal pure fixture builders for downstream Elixir applications testing
  RexEx event, program-status, and execution handlers offline.

  Contains no server implementation and starts no runtime processes.
  """

  alias RexEx.{Event, Exec, ProgramStatus, Target}

  @doc "Builds a `%RexEx.Event{}` for a top-level wire event type."
  @spec event(String.t(), keyword()) :: Event.t()
  def event(type, opts \\ []) when is_binary(type) and byte_size(type) > 0 do
    seq = Keyword.get(opts, :seq, 1)
    payload = Keyword.get(opts, :payload, %{})

    raw = %{
      "type" => "event",
      "seq" => seq,
      "payload" => %{"type" => type, "payload" => payload}
    }

    {:ok, decoded} = Event.from_envelope(raw)
    decoded
  end

  @doc "Builds a `%RexEx.Event{}` for a `session_event`."
  @spec session_event(String.t(), String.t(), map(), keyword()) :: Event.t()
  def session_event(session_id, session_event_type, payload \\ %{}, opts \\ [])
      when is_binary(session_id) and byte_size(session_id) > 0 and
             is_binary(session_event_type) and byte_size(session_event_type) > 0 and
             is_map(payload) do
    event("session_event",
      seq: Keyword.get(opts, :seq, 1),
      payload: %{
        "session_id" => session_id,
        "event" => %{"type" => session_event_type, "payload" => payload}
      }
    )
  end

  @doc "Builds a `%RexEx.Event{}` for a `block_event` inside a session."
  @spec block_event(String.t(), String.t(), String.t(), map(), keyword()) :: Event.t()
  def block_event(session_id, block_id, name, payload \\ %{}, opts \\ [])
      when is_binary(session_id) and byte_size(session_id) > 0 and
             is_binary(block_id) and byte_size(block_id) > 0 and
             is_binary(name) and byte_size(name) > 0 and is_map(payload) do
    creator = Keyword.get(opts, :creator_name, "com.superlogical.terminal")

    session_event(
      session_id,
      "block_event",
      %{
        "block_id" => block_id,
        "creator_name" => creator,
        "name" => name,
        "payload" => payload
      },
      opts
    )
  end

  @doc "Builds a `%RexEx.ProgramStatus{}` fixture from keyword overrides."
  @spec program_status(keyword()) :: ProgramStatus.t()
  def program_status(opts \\ []) do
    state = Keyword.get(opts, :state, :working)
    state_str = if is_atom(state), do: Atom.to_string(state), else: state
    updated_at = Keyword.get(opts, :updated_at, "2026-12-10T00:00:00Z")

    raw =
      %{"state" => state_str, "updated_at" => updated_at}
      |> put_if_present("id", Keyword.get(opts, :id))
      |> put_if_present("app", Keyword.get(opts, :app))
      |> put_if_present("effective_app", Keyword.get(opts, :effective_app))
      |> put_if_present("msg", Keyword.get(opts, :msg))
      |> put_if_present("title", Keyword.get(opts, :title))
      |> put_if_present("progress", Keyword.get(opts, :progress))
      |> put_if_present("kind", normalize_kind(Keyword.get(opts, :kind)))

    {:ok, record} = ProgramStatus.from_map(raw)
    record
  end

  @doc "Builds a `%RexEx.Exec.Result{}` fixture from keyword overrides."
  @spec exec_result(keyword()) :: Exec.Result.t()
  def exec_result(opts \\ []) do
    session_id = Keyword.get(opts, :session_id, "session:test")
    block_id = Keyword.get(opts, :block_id, "block:test")

    %Exec.Result{
      exit_code: Keyword.get(opts, :exit_code, 0),
      error: Keyword.get(opts, :error),
      output: Keyword.get(opts, :output, ""),
      truncated: Keyword.get(opts, :truncated, false),
      format: Keyword.get(opts, :format, "text"),
      session_id: session_id,
      target: Keyword.get(opts, :target, %Target{session_id: session_id, block_id: block_id}),
      cleanup: Keyword.get(opts, :cleanup, :ok)
    }
  end

  defp put_if_present(map, _key, nil), do: map
  defp put_if_present(map, key, value), do: Map.put(map, key, value)

  defp normalize_kind(nil), do: nil
  defp normalize_kind(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp normalize_kind(kind) when is_binary(kind), do: kind
end
