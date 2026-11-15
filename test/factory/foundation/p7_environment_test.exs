defmodule Factory.Foundation.P7EnvironmentTest do
  @moduledoc """
  P7 of the foundation proof — a block by the environment. The scripted builder declares
  `kind: environment` and the gate refuses the cycle: the task is `blocked` with no planner cycle
  and no step up the model ladder (one attempt). The human's "Reopen" on the board (the
  LiveView) creates the substitute `ready` with `attempts` 0, and, with the environment fixed,
  it is built, verified, reviewed and `done`.
  """

  use Factory.QueueWorkerCase, async: false

  import Factory.FoundationCase
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]
  import Phoenix.LiveViewTest

  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task, as: TaskSchema

  @endpoint FactoryWeb.Endpoint

  @moduletag :foundation
  @moduletag :capture_log
  @moduletag timeout: 240_000

  setup do
    test_provider!()
  end

  defp blocker(text) do
    %{
      type: :tool_use,
      id: "1",
      name: "report_result",
      arguments: %{"summary" => "could not prove it", "blocker" => text}
    }
  end

  defp run!(task, role, script) do
    needle = script!(script)
    assert :ok = Worker.execute(task.id, role)
    needle
  end

  @tag foundation: {:p7, :any}

  @tag ecosystem: :any
  test "#{cell(:any, :p7)} an environment blocker blocks with no planner; Reopen on the board " <>
         "clones it and the clone is done once the environment is fixed" do
    root = git_root!()
    write(root, ".gitignore", ".env-ready\n")
    write(root, "env.js", "if (!require('fs').existsSync('.env-ready')) process.exit(1)\n")
    {:ok, _} = git(root, ["add", "-A"])
    {:ok, %{code: 0}} = git(root, ["commit", "-m", "initial"])

    project = project_at!(root)
    task = task!(project, %{status: :ready, code: "T-001"})
    criterion_with_command!(task, "the environment is ready", "node env.js")

    run!(task, :builder, builder_script([blocker("kind: environment\nthe disk is full")]))
    assert Repo.get!(TaskSchema, task.id).status == :in_testing

    planner = run!(task, :verifier, [plan_response(2)])
    blocked = Repo.get!(TaskSchema, task.id)
    assert blocked.status == :blocked
    assert blocked.attempts == 1, "the environment climbed the model ladder"
    assert Fake.seen(planner) == [], "the planner was asked about the environment"

    assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == "planner")) ==
             []

    {:ok, view, _html} = live(build_conn(), "/board?project_id=#{project.id}")
    _ = render_async(view, 5_000)
    view |> element("#blocked-reopen-#{task.id}") |> render_click()

    clone = Repo.get_by!(TaskSchema, replanned_from_id: task.id)
    assert clone.status == :ready
    assert clone.attempts == 0

    # The environment is fixed: the clone goes all the way.
    File.write!(Path.join(root, ".env-ready"), "")
    run!(clone, :builder, builder_script([report("the environment is ready now")]))
    run!(clone, :verifier, [Fake.response()])
    assert Repo.get!(TaskSchema, clone.id).status == :in_review
    run!(clone, :reviewer, approving_reviewer())
    assert Repo.get!(TaskSchema, clone.id).status == :done

    record!(:p7, :any, :double)
  end
end
