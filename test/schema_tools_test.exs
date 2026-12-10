defmodule RexEx.SchemaToolsTest do
  use ExUnit.Case, async: true

  alias RexEx.Error
  alias RexEx.Generated.Revision31
  alias RexEx.Schema.{Diff, Generator, Snapshot, Validator}
  alias RexEx.Test.FakeTransport

  test "pinned sources are byte reproducible and stale or changed manifests do not validate" do
    for revision <- [30, 31] do
      assert {:ok, manifest} = Snapshot.read("schema_snapshots/#{revision}/manifest.json")
      assert {:ok, generated} = Generator.render(manifest)
      assert generated == File.read!("lib/rex_ex/generated/revision_#{revision}.ex")
      assert {:ok, ^generated} = Generator.render(manifest)
    end
  end

  @tag :tmp_dir
  test "detects a changed digest and atomically writes deterministic manifests", %{tmp_dir: temp} do
    path = Path.join(temp, "manifest.json")
    manifest = %{"format" => 1, "revision" => 31, "methods" => %{}}
    assert :ok = Snapshot.write(path, manifest)
    bytes = File.read!(path)
    assert :ok = Snapshot.write(path, manifest)
    assert File.read!(path) == bytes
    File.write!(path, String.replace(bytes, "\"revision\":31", "\"revision\":30"))
    assert {:error, :invalid_snapshot_or_digest} = Snapshot.read(path)
  end

  test "reports a breaking required field, enum change, and removed method" do
    before = %{
      "methods" => %{"a" => %{"args" => %{"required" => ["a"], "enum" => ["a", "b"]}}, "b" => %{}}
    }

    following = %{
      "methods" => %{"a" => %{"args" => %{"required" => ["a", "b"], "enum" => ["b"]}}}
    }

    assert Diff.compare(before, following) == [
             %{
               path: ["methods", "a", "args", "enum"],
               change: "changed",
               potentially_breaking: true
             },
             %{
               path: ["methods", "a", "args", "required"],
               change: "changed",
               potentially_breaking: true
             },
             %{path: ["methods", "b"], change: "removed", potentially_breaking: true}
           ]
  end

  test "flags a result field becoming optional and a result enum widening" do
    before = %{"methods" => %{"a" => %{"result" => %{"required" => ["a"], "enum" => ["x"]}}}}
    following = %{"methods" => %{"a" => %{"result" => %{"required" => [], "enum" => ["x", "y"]}}}}

    assert Diff.compare(before, following) == [
             %{
               path: ["methods", "a", "result", "enum"],
               change: "changed",
               potentially_breaking: true
             },
             %{
               path: ["methods", "a", "result", "required"],
               change: "changed",
               potentially_breaking: true
             }
           ]
  end

  test "validates local references, nested options and null independently of absence" do
    schema = %{
      "type" => "object",
      "required" => ["needed"],
      "additionalProperties" => false,
      "properties" => %{
        "needed" => %{"$ref" => "#/$defs/label"},
        "numbers" => %{"type" => "array", "items" => %{"type" => "integer", "minimum" => 2}}
      },
      "$defs" => %{"label" => %{"type" => ["string", "null"], "maxLength" => 2}}
    }

    assert :ok = Validator.validate(schema, %{"needed" => nil, "numbers" => [2, 3]})
    assert :ok = Validator.validate(schema, %{"needed" => "é字"})

    assert {:error, %Error{reason: %{path: ["needed"], reason: :required}}} =
             Validator.validate(schema, %{})

    assert {:error, %Error{reason: %{path: ["numbers", 0], reason: "minimum"}}} =
             Validator.validate(schema, %{"needed" => nil, "numbers" => [1]})

    assert {:error, %Error{kind: :invalid_payload}} =
             Validator.validate(schema, %{"needed" => <<255>>})

    assert {:error, %Error{reason: :unresolved_local_reference}} =
             Validator.check(%{"$ref" => "https://example.invalid/schema"})
  end

  test "generation reports unsupported keywords and collisions and never emits description code" do
    args = %{"type" => "object", "description" => "line\nraise(\"untrusted\")"}
    entry = %{"args" => args, "generate" => true, "kind" => "control"}
    manifest = %{"revision" => 31, "methods" => %{"a.b_c" => entry}}

    assert {:ok, source} = Generator.render(manifest)
    refute String.contains?(source, "\nraise(")

    assert {:error, {:name_collision, "a_b.c"}} =
             Generator.render(put_in(manifest["methods"]["a_b.c"], entry))

    bad = Map.put(entry, "args", %{"pattern" => "not supported"})

    assert {:error, {"a.b_c", %Error{reason: {:unsupported_keyword, "pattern"}}}} =
             Generator.render(put_in(manifest["methods"]["a.b_c"], bad))
  end

  test "generator wraps creator args under the verified block envelope" do
    client = start_supervised!({RexEx, socket: FakeTransport.path(), transport: FakeTransport})
    assert_receive {:dial, dial}
    send(dial, {:open, :ok})
    assert :ok = RexEx.await_ready(client)
    assert_receive {:activated, conn, wire}

    assert {:ok, target} = RexEx.Target.bind(client, "s", "b")
    task = Task.async(fn -> Revision31.com_superlogical_terminal_title(client, target) end)
    assert_receive {:request, ^wire, %{"method" => "session.attach", "id" => aid}}

    reply(conn, wire, aid, %{
      "view" => %{"session_id" => "s", "revision" => 1},
      "client_id" => "c"
    })

    assert_receive {:request, ^wire,
                    %{
                      "method" => "com.superlogical.terminal.title",
                      "id" => id,
                      "payload" => payload
                    }}

    assert payload == %{"session_id" => "s", "block_id" => "b", "args" => %{}}
    reply(conn, wire, id, %{"title" => "fixture", "extension" => 1})
    assert {:ok, %{"extension" => 1}} = Task.await(task)
  end

  defp reply(conn, wire, id, payload) do
    send(
      conn,
      {:receive, wire, [%{"type" => "response", "id" => id, "seq" => 0, "payload" => payload}]}
    )
  end
end
