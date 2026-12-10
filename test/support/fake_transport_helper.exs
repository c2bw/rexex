defmodule RexEx.Test.FakeTransport do
  @moduledoc false

  @behaviour RexEx.Transport

  def path do
    register("/fake/#{System.unique_integer([:positive])}")
  end

  def register(path) do
    owner = self()
    ready = make_ref()

    spawn(fn ->
      monitor = Process.monitor(owner)
      result = :global.register_name({__MODULE__, path}, self())
      send(owner, {ready, result})
      relay(owner, monitor)
    end)

    receive do
      {^ready, :yes} -> path
    after
      1_000 -> raise "unable to register fake transport"
    end
  end

  defp relay(owner, monitor) do
    receive do
      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        :ok

      message ->
        send(owner, message)
        relay(owner, monitor)
    end
  end

  @impl true
  def open(path, timeout, owner, %{revision_range: {_min, max} = range} = options) do
    peer = :global.whereis_name({__MODULE__, path})
    if options[:resume_token], do: send(peer, {:resume_offer, range})
    send(owner, {:dial_phase, self(), :handshaking})
    send(peer, {:dial, self()})

    receive do
      {:open, :ok} ->
        {:ok, %{peer: peer, ref: make_ref(), revision: max}}

      {:open, revision} when is_integer(revision) ->
        {:ok, %{peer: peer, ref: make_ref(), revision: revision}}

      {:open, revision, continuation} ->
        {:ok, %{peer: peer, ref: make_ref(), revision: revision, continuation: continuation}}

      {:open, {:error, reason}} ->
        {:error, reason}
    after
      timeout -> {:error, {:handshake, :timeout}}
    end
  end

  @impl true
  def contract(socket),
    do: %{
      revision: socket.revision,
      server_min: 0,
      server_max: 31,
      features: [],
      message_limit: 1_048_576
    }

  @impl true
  def continuation(socket), do: Map.get(socket, :continuation)

  @impl true
  def handoff(socket, owner), do: {:ok, Map.put(socket, :owner, owner)}

  @impl true
  def activate(socket) do
    send(socket.peer, {:activated, socket.owner, socket.ref})
    {:ok, socket, []}
  end

  @impl true
  def receive_message(%{ref: ref}, {:drop, ref}), do: {:error, :closed}

  def receive_message(%{ref: ref} = socket, {:receive, ref, messages}),
    do: {:ok, socket, messages}

  def receive_message(_socket, _message), do: :unknown

  @impl true
  def send_text(socket, text, _deadline, authorize) do
    send_hook(socket[:before_send])

    with {:ok, _remaining} <- authorize.() do
      send_hook(socket[:after_authorize])
      send(socket.peer, {:request, socket.ref, JSON.decode!(text)})
      {:ok, socket}
    end
  end

  defp send_hook(nil), do: :ok

  defp send_hook({peer, label}) do
    send(peer, {label, self()})

    receive do
      {:release, ^label} -> :ok
    after
      2_000 -> raise "test transport was not released"
    end
  end

  @impl true
  def close(socket) do
    send(socket.peer, {:closed, socket.ref})
    :ok
  end
end
