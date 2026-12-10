defmodule RexEx.Supervisor do
  @moduledoc false

  use Supervisor

  def start_link(config), do: Supervisor.start_link(__MODULE__, config)

  def streams(client), do: {:via, Registry, {RexEx.ConnectionRegistry, {:streams, client}}}

  @impl true
  def init(config) do
    client = self()

    streams =
      Supervisor.child_spec({DynamicSupervisor, strategy: :one_for_one, name: streams(client)},
        id: RexEx.StreamSupervisor
      )

    Supervisor.init([streams, {RexEx.Connection, Map.put(config, :client, client)}],
      strategy: :one_for_all
    )
  end
end
