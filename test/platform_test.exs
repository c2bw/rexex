defmodule RexEx.PlatformTest do
  use ExUnit.Case, async: true

  alias RexEx.{Destination, Error, Platform}

  test "effective user identity matches ownership of a newly created file" do
    root = if :os.type() == {:unix, :darwin}, do: "/private/tmp", else: System.tmp_dir!()
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(8), padding: false)
    path = Path.join(root, "rexex-uid-" <> suffix)
    File.write!(path, "", [:exclusive])
    on_exit(fn -> File.rm(path) end)

    assert {:ok, %{uid: uid}} = File.stat(path)
    assert {:ok, ^uid} = Platform.effective_uid()

    case :os.type() do
      {:unix, :linux} ->
        assert {:ok, "/run/user/#{uid}/rex/server.sock"} == Platform.default_socket()

      {:unix, :darwin} ->
        assert {:error, :socket_required} = Platform.default_socket()

        assert {:error, %Error{kind: :unsupported_platform, reason: :download_destination}} =
                 Destination.validate(path <> ".download")
    end
  end
end
