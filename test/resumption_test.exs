defmodule RexEx.ResumptionTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Events, Secret}
  alias RexEx.Test.FakeTransport

  test "a rejected resume starts a fresh epoch without replaying pending work" do
    {client, conn, wire} = client()
    assert {:ok, sub} = Events.subscribe(client)
    pending = Task.async(fn -> RexEx.call(client, "session.create", %{}) end)
    assert_receive {:request, ^wire, %{"method" => "session.create"}}
    send(conn, {:drop, wire})

    assert_receive {:rex_ex, ^sub, {:error, %Error{kind: :event_loss}}}
    assert {:error, %Error{outcome: :outcome_unknown}} = Task.await(pending)
    assert_receive {:resume_offer, {31, 31}}
    assert_receive {:dial, dial}
    send(dial, {:open, 31, continuation("new-id", false)})
    assert :ok = RexEx.await_ready(client)
    assert %{resume: :rejected, epoch: 2} = RexEx.connection_status(client)
    refute_receive {:request, _, _}
  end

  test "an expired resume candidate opens fresh without offering its token" do
    {client, conn, wire} = client(reconnect_min: 400, reconnect_max: 400)
    assert {:ok, sub} = Events.subscribe(client)
    send(conn, {:drop, wire})
    assert_receive {:rex_ex, ^sub, {:error, %Error{kind: :event_loss}}}

    :sys.replace_state(conn, fn state ->
      put_in(state.resume_candidate.deadline, System.monotonic_time(:millisecond) - 1)
    end)

    assert_receive {:dial, dial}, 1_000
    refute_received {:resume_offer, _range}
    send(dial, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert %{resume: :expired, epoch: 2} = RexEx.connection_status(client)
  end

  test "rejects a resume that claims a different client identity" do
    {client, conn, wire} = client()
    send(conn, {:drop, wire})
    assert_receive {:resume_offer, {31, 31}}
    assert_receive {:dial, dial}
    send(dial, {:open, 31, continuation("other-id", true)})
    assert_receive {:dial, fresh}
    refute_received {:resume_offer, _range}
    send(fresh, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert %{resume: :rejected, epoch: 2} = RexEx.connection_status(client)
  end

  test "resume tokens are redacted during inspection" do
    token = Secret.wrap("fixture-sensitive-value")
    refute inspect(%{token: token}) =~ "fixture-sensitive-value"
  end

  defp client(opts \\ []) do
    config =
      Keyword.merge(
        [
          socket: FakeTransport.path(),
          transport: FakeTransport,
          resume: true,
          reconnect_min: 5,
          reconnect_max: 20
        ],
        opts
      )

    client = start_supervised!({RexEx, config})
    assert_receive {:dial, dial}
    send(dial, {:open, 31, continuation("old-id", false)})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}
    {client, conn, wire}
  end

  defp continuation(id, resumed),
    do: %{id: id, token: Secret.wrap("fixture-sensitive-value"), resumed: resumed}
end
