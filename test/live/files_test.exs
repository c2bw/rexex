defmodule RexEx.Live.FilesTest do
  use ExUnit.Case

  alias RexEx.{Error, Files, Layout, Sessions}

  @moduletag :live
  @moduletag :linux_downloads

  for revision <- [30, 31] do
    test "publishes exact native binary and empty downloads on revision #{revision}" do
      client =
        start_supervised!(
          {RexEx, socket: System.fetch_env!("REXEX_SOCKET"), api_revision: unquote(revision)}
        )

      assert :ok = RexEx.await_ready(client)
      nonce = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
      dir = Path.join("/tmp", "rexex-live-download-" <> nonce)
      File.mkdir!(dir)
      File.chmod!(dir, 0o700)
      layout = Layout.terminal(shell: "none", command: ["/bin/sh"])

      assert {:ok, session} =
               Sessions.create(client, label: "rexex-download-" <> nonce, layout: layout)

      try do
        assert [%{blocks: [target]}] = session.initial_windows
        payload = :binary.copy(<<0, 0xC3, 0xA9, 0xFF>>, 35_000)
        source = Path.join(dir, "source")
        destination = Path.join(dir, "binary-copy")
        File.write!(source, payload)
        sha = :crypto.hash(:sha256, payload) |> Base.encode16(case: :lower)

        assert {:ok, %{bytes: 140_000, sha256: ^sha}} =
                 Files.download(client, target, source, destination, sha256: sha)

        assert File.read!(destination) == payload
        assert {:ok, %{mode: mode}} = File.stat(destination)
        assert Bitwise.band(mode, 0o777) == 0o600

        assert {:error, %Error{kind: :destination_exists}} =
                 Files.download(client, target, source, destination)

        assert {:error, %Error{kind: :integrity_mismatch}} =
                 Files.download(client, target, source, Path.join(dir, "bad-digest"),
                   sha256: String.duplicate("0", 64)
                 )

        refute File.exists?(Path.join(dir, "bad-digest"))

        assert {:error, %Error{kind: :transfer_size_limit}} =
                 Files.download(client, target, source, Path.join(dir, "too-small"),
                   max_bytes: 10
                 )

        refute File.exists?(Path.join(dir, "too-small"))

        File.write!(source, "")

        assert {:ok, %{bytes: 0}} =
                 Files.download(client, target, source, Path.join(dir, "empty-copy"),
                   max_bytes: 0
                 )

        assert File.read!(Path.join(dir, "empty-copy")) == ""
        assert Enum.sort(File.ls!(dir)) == ["binary-copy", "empty-copy", "source"]
      after
        assert :ok = Sessions.destroy(client, session.id)
        File.rm_rf!(dir)
      end
    end
  end
end
