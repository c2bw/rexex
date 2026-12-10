defmodule RexEx.Endpoint do
  @moduledoc """
  Explicit Unix-socket connections on Linux.

  A bridge is a caller-managed authenticated channel exposed as a private
  local Unix socket. RexEx checks the claimed Rex host ID on that channel.
  The caller supplies and enforces the bridge's authentication, encryption,
  and upstream authorization.
  """

  alias RexEx.Error

  @derive {Inspect, only: [:kind]}
  @enforce_keys [:kind, :path]
  defstruct [:kind, :path, :expected_host_id]

  @opaque t :: %__MODULE__{
            kind: :unix | :bridge,
            path: binary(),
            expected_host_id: binary() | nil
          }

  @doc "Builds an endpoint from an absolute Unix socket path."
  @spec unix(binary()) :: {:ok, t()} | {:error, Error.t()}
  def unix(path) do
    with :ok <- validate_path(path), do: {:ok, %__MODULE__{kind: :unix, path: path}}
  end

  @doc """
  Builds an experimental endpoint for an existing, authorized private bridge.

  The expected host ID comes from a separately trusted observation. Only
  control operations are available on a bridge endpoint.
  """
  @spec bridge(binary(), binary()) :: {:ok, t()} | {:error, Error.t()}
  def bridge(path, expected_host_id)
      when is_binary(expected_host_id) and byte_size(expected_host_id) in 1..128 do
    with :ok <- validate_path(path) do
      {:ok, %__MODULE__{kind: :bridge, path: path, expected_host_id: expected_host_id}}
    end
  end

  def bridge(_path, _host_id), do: Error.result(:invalid_endpoint_identity)

  @doc "Parses a local Unix URI or an absolute path. Other schemes are rejected."
  @spec parse(binary()) :: {:ok, t()} | {:error, Error.t()}
  def parse("unix:///" <> path) do
    if String.contains?(path, ["?", "#"]),
      do: Error.result(:unsupported_endpoint),
      else: unix(URI.decode("/" <> path))
  end

  def parse("/" <> _rest = path), do: unix(path)
  def parse(_endpoint), do: Error.result(:unsupported_endpoint)

  @doc false
  def validate(%__MODULE__{kind: :unix, path: path, expected_host_id: nil}), do: unix(path)

  def validate(%__MODULE__{kind: :bridge, path: path, expected_host_id: host_id}),
    do: bridge(path, host_id)

  def validate(_endpoint), do: Error.result(:unsupported_endpoint)

  defp validate_path(<<"/", rest::binary>>) when byte_size(rest) > 0 do
    if :binary.match(rest, <<0>>) == :nomatch, do: :ok, else: Error.result(:invalid_socket_path)
  end

  defp validate_path(_path), do: Error.result(:invalid_socket_path)
end
