defmodule RexEx.Live.DataProtocolTest do
  use ExUnit.Case

  alias RexEx.{Layout, Sessions, Terminals}

  @moduletag :live

  test "shares terminal data and observes nonce-tagged exit metadata" do
    client = start_supervised!({RexEx, socket: System.fetch_env!("REXEX_SOCKET")})
    assert :ok = RexEx.await_ready(client)
    nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
    layout = Layout.terminal(shell: "none", command: ["/bin/sh"], exit_on_completion: false)
    assert {:ok, session} = Sessions.create(client, label: "rexex-data-" <> nonce, layout: layout)

    try do
      assert [%{blocks: [target]}] = session.initial_windows
      assert {:ok, {owner, first_ref} = first} = Terminals.subscribe_stream(client, target)

      assert_receive {:rex_ex, ^first_ref,
                      {:ready, %{channel_nonce: channel, starts_at: :beginning}}},
                     3_000

      assert is_integer(channel) and channel > 0
      assert_receive {:rex_ex, ^first_ref, {:data, initial}}, 3_000
      assert :ok = Terminals.ack_stream(first)

      assert {:ok, {^owner, second_ref} = second} = Terminals.subscribe_stream(client, target)

      assert_receive {:rex_ex, ^second_ref,
                      {:ready, %{channel_nonce: ^channel, starts_at: :live}}}

      assert {:ok, _bytes} =
               Terminals.write_line(client, target, "printf '%s%s\\n' 'data-' '#{nonce}'; exit 0")

      marker = "data-" <> nonce
      deadline = System.monotonic_time(:millisecond) + 4_000
      assert :ok = observe_output(first, initial, marker, channel, deadline)
      assert :ok = observe_output(second, "", marker, channel, deadline)

      ref = Process.monitor(owner)
      assert :ok = Terminals.unsubscribe_stream(first)
      refute_received {:DOWN, ^ref, :process, ^owner, _reason}
      assert :ok = Terminals.unsubscribe_stream(second)
      assert_receive {:DOWN, ^ref, :process, ^owner, :normal}
    after
      assert :ok = Sessions.destroy(client, session.id)
    end
  end

  defp observe_output({_owner, ref} = subscription, bytes, marker, nonce, deadline)
       when byte_size(bytes) <= 262_144 do
    prefix = <<27, ?_>> <> "rex1;#{nonce};"

    if :binary.match(bytes, marker) != :nomatch and exit_metadata?(bytes, prefix) do
      :ok
    else
      receive do
        {:rex_ex, ^ref, {:data, chunk}} ->
          assert :ok = Terminals.ack_stream(subscription)
          observe_output(subscription, bytes <> chunk, marker, nonce, deadline)

        {:rex_ex, ^ref, {:error, _error} = error} ->
          error
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :deadline}
      end
    end
  end

  defp observe_output(_subscription, _bytes, _marker, _nonce, _deadline),
    do: {:error, :observation_limit}

  defp exit_metadata?(bytes, prefix) do
    [_before | candidates] = :binary.split(bytes, prefix, [:global])

    Enum.any?(candidates, fn candidate ->
      case :binary.split(candidate, <<27, ?\\>>) do
        [json, _rest] ->
          match?({:ok, %{"type" => "child_exited", "exit_code" => 0}}, JSON.decode(json))

        _partial ->
          false
      end
    end)
  end
end
