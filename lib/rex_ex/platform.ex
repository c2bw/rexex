defmodule RexEx.Platform do
  @moduledoc false

  def default_socket do
    case :os.type() do
      {:unix, :linux} ->
        with {:ok, uid} <- effective_uid(), do: {:ok, "/run/user/#{uid}/rex/server.sock"}

      _platform ->
        {:error, :socket_required}
    end
  end

  def effective_uid do
    case :os.type() do
      {:unix, :linux} ->
        with {:ok, status} <- File.read("/proc/self/status"),
             [effective] <-
               Regex.run(~r/^Uid:[ \t]+[0-9]+[ \t]+([0-9]+)[ \t]/m, status,
                 capture: :all_but_first
               ) do
          parse_uid(effective)
        else
          _unavailable -> {:error, :effective_uid_unavailable}
        end

      {:unix, :darwin} ->
        darwin_uid()

      _platform ->
        {:error, :unsupported_platform}
    end
  end

  # Download publication currently relies on Linux directory trust checks.
  # Darwin ACLs can grant write access independently of the POSIX mode bits.
  def download_uid do
    if :os.type() == {:unix, :linux},
      do: effective_uid(),
      else: {:error, :unsupported_platform}
  end

  defp darwin_uid do
    case System.cmd("/usr/bin/id", ["-u"], stderr_to_stdout: true) do
      {uid, 0} -> parse_uid(String.trim(uid))
      {_output, _exit_status} -> {:error, :effective_uid_unavailable}
    end
  rescue
    ErlangError -> {:error, :effective_uid_unavailable}
  end

  defp parse_uid(uid) do
    case Integer.parse(uid) do
      {value, ""} when value >= 0 -> {:ok, value}
      _invalid -> {:error, :effective_uid_unavailable}
    end
  end
end
