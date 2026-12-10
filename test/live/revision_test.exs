defmodule RexEx.Live.RevisionTest do
  use ExUnit.Case

  alias RexEx.{Capabilities, Schema, Server, Sessions}

  @moduletag :live

  for revision <- [30, 31] do
    test "negotiates revision #{revision} and reads native metadata" do
      revision = unquote(revision)

      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: revision}
        )

      assert :ok = RexEx.await_ready(client)
      assert %{revision: ^revision} = RexEx.connection_status(client)
      assert {:ok, %{"rex_version" => _}} = Server.version(client)
      assert {:ok, sessions} = Sessions.list(client)
      assert is_list(sessions)

      assert {:ok, %Capabilities{revision: ^revision, methods: methods, identity: identity}} =
               Server.capabilities(client)

      assert is_binary(identity.instance_id)
      assert Map.has_key?(methods, "server.version")

      assert {:ok, %{source: :live, revision: ^revision, schema: %{"name" => "session.create"}}} =
               Schema.describe(client, "session.create")
    end
  end
end
