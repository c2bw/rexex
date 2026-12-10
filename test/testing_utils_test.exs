defmodule RexEx.TestingUtilsTest do
  use ExUnit.Case, async: true

  alias RexEx.{Error, Event, Exec, Layout, ProgramStatus, Target, Testing, Workspace}

  test "Testing builders produce valid Event, ProgramStatus, and Exec.Result fixtures" do
    ev = Testing.event("session_destroyed", seq: 4, payload: %{"session_id" => "s1"})
    assert %Event{seq: 4, type: "session_destroyed", session_id: "s1"} = ev

    se = Testing.session_event("s1", "session_label_changed", %{"label" => "new"}, seq: 5)
    assert %Event{seq: 5, session_id: "s1", session_event: "session_label_changed"} = se

    be =
      Testing.block_event(
        "s1",
        "b1",
        "program_status_changed",
        %{
          "id" => "",
          "reason" => "report",
          "record" => %{"state" => "working", "updated_at" => "2026-12-10T00:00:00Z"}
        },
        seq: 6
      )

    assert {:ok, %{"" => %ProgramStatus{state: :working}}} = ProgramStatus.apply_event(%{}, be)

    ps = Testing.program_status(state: :blocked, kind: :permission, app: "mix", progress: 50)
    assert %ProgramStatus{state: :blocked, kind: :permission, app: "mix", progress: 50} = ps

    res = Testing.exec_result(exit_code: 2, output: "err", truncated: true)
    assert %Exec.Result{exit_code: 2, output: "err", truncated: true, cleanup: :ok} = res
  end

  test "Layout.block/2 builds generic creator nodes and Workspace.target/2 looks up by block_id" do
    node = Layout.block("com.example.custom", label: "custom", options: %{"k" => "v"})

    assert node == %{
             "block" => %{
               "flavor" => "com.example.custom",
               "label" => "custom",
               "options" => %{"k" => "v"}
             }
           }

    assert_raise ArgumentError, fn -> Layout.block("com.example.custom", unknown: 1) end

    t1 = %Target{session_id: "s1", block_id: "b1"}
    ws = %Workspace{client: self(), session_id: "s1", ownership: :owned, active_target: t1}
    assert {:ok, ^t1} = Workspace.target(ws, "b1")
    assert {:error, %Error{kind: :invalid_target}} = Workspace.target(ws, "missing")
  end
end
