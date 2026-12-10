defmodule RexEx.Secret do
  @moduledoc false

  @derive {Inspect, only: []}
  @enforce_keys [:value]
  defstruct [:value]

  def wrap(value) when is_binary(value), do: %__MODULE__{value: value}
  def reveal(%__MODULE__{value: value}), do: value
end
