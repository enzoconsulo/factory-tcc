defmodule Factory.Foundation.P6ReplanTest do
  @moduledoc """
  P6 of the foundation proof — replanning a substitute. A blocked task is replanned, and its
  first substitute, which changed the `_management/ci.json` it had in its areas, is blocked and
  replanned in turn: every code is unique (the sibling substitute is still in the database), the
  planner's cost is recorded against each original, and the substitute of the substitute inherits
  the `ci.json` its original wrote. Scripted planner, real git, `:worktree`.
  """

  use Factory.QueueWorkerCase, async: false

  import Factory.FoundationCase

  alias Factory.Autopilot.History
  alias Factory.Planner
  alias Factory.Provider.Fake
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Workspace
  alias Factory.Tasks.Task, as: TaskSchema

  @moduletag :foundation
  @moduletag :capture_log
  @moduletag timeout: 240_000

  setup do
    test_provider!()
  end

  defp plan_needle(count) do
    tasks =
      for id <- 1..count do
        %{
          "id" => id,
          "title" => "slice #{id}",
          "goal" => "slice #{id} exists",
          "context" => "part of the foundation",
          "areas" => ["_management/ci.json", "lib/slice_#{id}.ex"],
          "criteria" => [%{"text" => "slice #{id} works", "command" => "mix test"}],
          "dependencies" => if(id == 1, do: [], else: [id - 1])
        }
      end

    text = "```json\n" <> Jason.encode!(%{"tasks" => tasks}) <> "\n```"
    # The configured provider is the queue's `TestProvider`, which reads the script from here.
    script!([Fake.response(blocks: [text(text)])])
  end

  defp stuck!(task),
    do: task |> Ecto.Changeset.change(status: :blocked, attempts: 3) |> Repo.update!()

  @tag foundation: {:p6, :any}

  @tag ecosystem: :any
  test "#{cell(:any, :p6)} a substitute replanned again gets unique codes, the planner's cost " <>
         "and its original's ci.json" do
    base = base!("p6")

    root =
      repo!(Path.join(base, "repo"), %{
        "_management/ci.json" => ~s({"stages": []}\n),
        "README.md" => "x\n"
      })

    project = project_at!(root)
    opts = wt_opts(base)
    original = task!(project, %{code: "T-001", status: :blocked, attempts: 3})
    area!(original, "_management/ci.json")

    assert {:ok, %{tasks: [first, second]}} =
             Planner.replan(original, "stuck", needle: plan_needle(2))

    assert Enum.map([first, second], & &1.code) == ["T-001a", "T-001b"]
    assert History.task_spent(original.id) > 0.0

    # The first substitute writes the ci.json it was given, commits, and gets stuck.
    {:ok, %{root: tree}} =
      Workspace.for_task(Repo.preload(first, [:project, :areas]), :builder, opts)

    write!(tree, "_management/ci.json", ~s({"stages": [], "written_by": "T-001a"}\n))
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "T-001a: the ci.json"])
    :ok = Worktree.remove(root, project.id, "T-001a", Workspace.worktree_opts(opts))
    second |> Ecto.Changeset.change(status: :cancelled) |> Repo.update!()

    assert {:ok, %{tasks: again}} =
             Planner.replan(stuck!(Repo.get!(TaskSchema, first.id)), "stuck again",
               needle: plan_needle(2)
             )

    assert Enum.map(again, & &1.code) == ["T-001aa", "T-001ab"]
    assert History.task_spent(first.id) > 0.0

    codes = Repo.all(from(t in TaskSchema, where: t.project_id == ^project.id, select: t.code))
    assert length(codes) == length(Enum.uniq(codes))

    # The substitute of the substitute inherits its original's ci.json.
    heir = Repo.preload(hd(again), [:project, :areas, replanned_from: :areas])
    assert {:ok, %{root: heir_tree}} = Workspace.for_task(heir, :builder, opts)

    assert File.read!(Path.join(heir_tree, "_management/ci.json")) =~ "T-001a",
           "the substitute of the substitute did not inherit the ci.json of its original"

    record!(:p6, :any, :double)
  end
end
