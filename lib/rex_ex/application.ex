defmodule RexEx.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    Supervisor.start_link(
      [{Registry, keys: :unique, name: RexEx.ConnectionRegistry}],
      strategy: :one_for_one
    )
  end
end
