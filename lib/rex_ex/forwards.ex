defmodule RexEx.Forwards do
  @moduledoc """
  Owned loopback TCP forwarding through Rex's native dial blocks.

  The listener is on the SDK machine. The destination is on the machine
  running Rex. Both addresses are literal IPv4 loopback. The caller
  explicitly selects a session for the detached tunnel block.
  """

  alias RexEx.{Config, Error, ForwardOwner, Protocol, Request, Target}

  @enforce_keys [:pid, :address, :target]
  defstruct [:pid, :address, :target]

  @type t :: %__MODULE__{
          pid: pid(),
          address: {String.t(), :inet.port_number()},
          target: Target.t()
        }

  @doc """
  Opens a local forward with `:session_id` and `:destination`.
  `:listen` defaults to `{"127.0.0.1", 0}`, selecting a free port.
  `:max_connections` defaults to 8, `:timeout` to 5,000 ms for setup,
  and `:idle_timeout` to 30,000 ms per relay. A peer that stops reading for
  that long also ends its relay. The process that opens the
  forward owns it. A control interruption ends it and can prevent cleanup
  of the detached block; inspect the returned target when reconciling.
  """
  @spec open(RexEx.client(), keyword()) :: {:ok, t()} | {:error, Error.t()}
  def open(client, opts) when is_pid(client) do
    entered = Request.now()

    with {:ok, options} <- options(opts) do
      setup =
        Map.merge(options, %{
          deadline: entered + options.timeout,
          gate: :atomics.new(1, []),
          authorization: Request.ticket(),
          label: Protocol.stream_ref("rexex-forward-")
        })

      open_until(client, setup)
    end
  end

  def open(_client, _opts), do: Error.result(:invalid_client)

  defp open_until(client, setup) do
    with {:ok, pid} <-
           RexEx.connection_call(client, {:forward_owner, self(), setup}, setup.deadline) do
      ForwardOwner.ready(pid, setup)
    else
      {:error, error} ->
        case ForwardOwner.cancel_setup_request(setup) do
          :not_sent ->
            {:error, error}

          :outcome_unknown ->
            Error.result(
              error.kind,
              %{session_id: setup.sid, label: setup.label},
              :outcome_unknown
            )
        end
    end
  end

  @doc "Closes the original owner's forward and attempts cleanup of its owned Rex block."
  @spec close(RexEx.client(), t()) :: :ok | {:error, Error.t()}
  def close(client, %__MODULE__{pid: pid}), do: ForwardOwner.call(pid, {:close, client}, 3_000)
  def close(_client, _forward), do: Error.result(:invalid_forward)

  defp options(opts) do
    fields = %{
      session_id: &(is_binary(&1) and &1 != ""),
      direction: &(&1 == :local),
      listen: &listen?/1,
      destination: &destination?/1,
      max_connections: &(&1 in 1..32),
      timeout: &Config.valid_timeout?/1,
      idle_timeout: &Config.valid_timeout?/1
    }

    with {:ok, %{"session_id" => sid, "destination" => {_, destination}} = params} <-
           RexEx.Domain.params(opts, fields) do
      {_, listen} = Map.get(params, "listen", {"127.0.0.1", 0})

      {:ok,
       %{
         sid: sid,
         listen: listen,
         destination: destination,
         max_connections: Map.get(params, "max_connections", 8),
         timeout: min(Map.get(params, "timeout", 5_000), 30_000),
         idle_timeout: Map.get(params, "idle_timeout", 30_000)
       }}
    else
      _invalid -> Error.result(:invalid_forward_options)
    end
  end

  defp listen?({"127.0.0.1", port}), do: port in 0..65_535
  defp listen?(_address), do: false
  defp destination?({"127.0.0.1", port}), do: port in 1..65_535
  defp destination?(_address), do: false
end
