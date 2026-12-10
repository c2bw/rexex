defmodule RexEx.Session do
  @moduledoc "A created session and the windows returned by its creation result."

  @enforce_keys [:id, :initial_windows, :data]
  defstruct [:id, :initial_windows, :data]

  @type t :: %__MODULE__{id: String.t(), initial_windows: [RexEx.Window.t()], data: map()}
end
