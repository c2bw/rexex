defmodule RexEx.Live.ServerVersionTest do
  use ExUnit.Case

  @moduletag :live

  test "negotiates revision 31 and reads the version from a real Rex server" do
    path = System.fetch_env!("REXEX_SOCKET")

    assert {:ok, %{"rex_version" => version, "api_revision" => revision}} =
             RexEx.server_version(path)

    assert is_binary(version) and version != ""
    assert is_integer(revision) and revision >= 31
  end
end
