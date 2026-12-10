defmodule RexEx.Error do
  @moduledoc """
  A RexEx error with an explicit request outcome.

  Every error carries:
  - `:kind` — machine-readable atom classifying the failure (for example
    `:timeout`, `:busy`, `:not_ready`, `:server`, `:event_loss`,
    `:invalid_options`, `:invalid_target`, `:connection_changed`).
  - `:reason` — additional structured detail (such as the Rex server error map
    `%{"code" => ..., "message" => ..., "status" => ...}` when `kind == :server`).
  - `:outcome` — delivery certainty:
    - `:not_sent` — rejected locally before writing to the transport; safe to
      inspect or retry by the caller.
    - `:outcome_unknown` — the request reached the transport send path before a
      timeout or disconnect; the server may have executed it. RexEx never
      replays ambiguous requests automatically.
    - `:server_replied` — Rex returned an explicit error response or a response
      that failed structural validation.
  """

  defexception [:kind, :reason, outcome: :not_sent]

  @typedoc "Delivery certainty for the failed operation."
  @type outcome :: :not_sent | :outcome_unknown | :server_replied

  @type t :: %__MODULE__{
          kind: atom(),
          reason: term(),
          outcome: outcome()
        }

  @impl true
  def message(%__MODULE__{kind: kind, outcome: outcome}), do: "RexEx #{kind} (#{outcome})"

  @doc false
  def result(kind, reason \\ nil, outcome \\ :not_sent),
    do: {:error, %__MODULE__{kind: kind, reason: reason, outcome: outcome}}
end
