defmodule Factory.Foundation.P7EnvironmentTest do
  @moduledoc """
  P7 of the foundation proof — a block by the environment (R-Z28). The scripted builder declares
  `kind: environment` and the gate refuses the cycle: the first of its lineage goes ONCE to the
  planner, with the motive `environment: <text>` and no step up the model ladder (one attempt);
  the original is cancelled and the substitutes are born with `replanned_from`. A substitute
  whose builder declares the environment again is `blocked` for a human, the planner unasked
  (once per lineage). The human's "Reopen" on the board (the LiveView) creates its clone `ready`
  with `attempts` 0, and, with the environment fixed, it is built, verified, reviewed and `done`.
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

  # Two substitutes that keep the original's criterion: the clone the human reopens proves the
  # environment `env.js` checks.
  defp plan_keeping_the_criterion do
    tasks =
      for id <- 1..2 do
        %{
          "id" => id,
          "title" => "slice #{id}",
          "goal" => "slice #{id} exists",
          "areas" => ["lib/slice_#{id}.ex"],
          "criteria" => [%{"text" => "the environment is ready", "command" => "node env.js"}],
          "dependencies" => if(id == 1, do: [], else: [id - 1])
        }
      end

    Fake.response(blocks: [text("```json\n" <> Jason.encode!(%{"tasks" => tasks}) <> "\n```")])
  end

  defp planner_cycles(task),
    do: Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == "planner"))

  @tag foundation: {:p7, :any}

  @tag ecosystem: :any
  test "#{cell(:any, :p7)} an environment blocker goes once to the planner, then blocks for a " <>
         "human; Reopen on the board clones it and the clone is done once the environment is fixed" do
    root = git_root!()
    write(root, ".gitignore", ".env-ready\n")
    write(root, "env.js", "if (!require('fs').existsSync('.env-ready')) process.exit(1)\n")
    {:ok, _} = git(root, ["add", "-A"])
    {:ok, %{code: 0}} = git(root, ["commit", "-m", "initial"])

    project = project_at!(root)
    task = task!(project, %{status: :ready, code: "T-001"})
    criterion_with_command!(task, "the environment is ready", "node env.js")

    # First of its lineage: the planner, once, with the builder's text as the motive.
    run!(task, :builder, builder_script([blocker("kind: environment\nthe disk is full")]))
    assert Repo.get!(TaskSchema, task.id).status == :in_testing

    planner = run!(task, :verifier, [plan_keeping_the_criterion()])
    replanned = Repo.get!(TaskSchema, task.id)
    assert replanned.status == :cancelled
    assert replanned.attempts == 1, "the environment climbed the model ladder"
    assert [asked] = Fake.seen(planner), "the planner was not asked once"
    assert inspect(asked.messages) =~ "Reason: environment: the disk is full"
    assert [_] = planner_cycles(task)

    substitute = Repo.get_by!(TaskSchema, replanned_from_id: task.id, code: "T-001a")
    assert substitute.status == :ready

    # Already the result of a replan: blocked for a human, the planner unasked.
    run!(substitute, :builder, builder_script([blocker("kind: environment\nthe disk is full")]))
    assert Repo.get!(TaskSchema, substitute.id).status == :in_testing

    planner = run!(substitute, :verifier, [plan_keeping_the_criterion()])
    blocked = Repo.get!(TaskSchema, substitute.id)
    assert blocked.status == :blocked
    assert blocked.attempts == 1, "the environment climbed the model ladder"
    assert Fake.seen(planner) == [], "the planner was asked twice in one lineage"
    assert planner_cycles(substitute) == []

    [ladder] = Repo.all(from(c in Cycle, where: c.task_id == ^blocked.id and c.role == "ladder"))
    assert String.starts_with?(ladder.report, "environment: the disk is full")

    {:ok, view, _html} = live(build_conn(), "/board?project_id=#{project.id}&view=board")
    _ = render_async(view, 5_000)
    view |> element("#blocked-reopen-#{blocked.id}") |> render_click()

    clone = Repo.get_by!(TaskSchema, replanned_from_id: blocked.id)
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
