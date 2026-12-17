defmodule Factory.Queue.Worker.AreaGrantTest do
  @moduledoc """
  A `kind: scope` blocker that names, in a `files:` line, the files outside the areas the fix
  needs (FAB-405.9): the gate's refusal is answered with an AREA GRANT, once per task, instead of
  a replan. The files join the task's areas, a `ladder` cycle `areas_granted` records them, and
  the task goes back to its builder as a common rework. Any condition that fails takes exactly
  the road of before (`Settle.exhausted/3`).
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.Queue.Worker.Plan
  alias Factory.Rework.Ladder
  alias Factory.Tasks.Area
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task, as: TaskSchema

  setup do
    provider_before = Application.get_env(:factory, :provider)
    Application.put_env(:factory, :provider, TestProvider)

    on_exit(fn ->
      case provider_before do
        nil -> Application.delete_env(:factory, :provider)
        module -> Application.put_env(:factory, :provider, module)
      end

      Application.delete_env(:factory, :test_needle)
    end)

    :ok
  end

  # --- helpers -----------------------------------------------------------------------------

  defp blocker_report(blocker, id \\ "1") do
    %{
      type: :tool_use,
      id: id,
      name: "report_result",
      arguments: %{"summary" => "did what the areas allow", "blocker" => blocker}
    }
  end

  defp write_block(path, content, id) do
    %{type: :tool_use, id: id, name: "write", arguments: %{"path" => path, "content" => content}}
  end

  defp scope(files, text \\ "the suite breaks there; the change is one line"),
    do: "kind: scope\nfiles: #{Enum.join(files, ", ")}\n#{text}"

  # The builder's whole cycle; returns the needle, so a test reads what the builder was told.
  defp build!(task, blocks, opts \\ []) do
    needle = script!([Fake.response(blocks: blocks, stop_reason: :tool_use), Fake.response()])
    assert :ok = Worker.execute(task.id, :builder, opts)
    needle
  end

  defp ready_task!(criteria, attrs \\ %{}) do
    {task, root} = verifier_task!(criteria)
    {:ok, _} = git(root, ["add", "-A"])
    {:ok, %{code: 0}} = git(root, ["commit", "-m", "initial"])

    task =
      task |> Ecto.Changeset.change(Map.merge(%{status: :ready}, attrs)) |> Repo.update!()

    {task, root}
  end

  # The builder declares `blocker` and the verifier refuses (`node bad.js`); returns the needle
  # the planner would consume if it were called.
  defp refused_with!(task, blocker) do
    _ = build!(task, [blocker_report(blocker)])
    assert Repo.get!(TaskSchema, task.id).status == :in_testing

    needle = script!([plan_response(2)])
    assert :ok = Worker.execute(task.id, :verifier)
    needle
  end

  defp other_task!(task, attrs, area) do
    other = task!(%{id: task.project_id}, attrs)
    area!(other, area)
    other
  end

  defp depends!(task, on) do
    %Dependency{}
    |> Dependency.changeset(%{task_id: task.id, depends_on_id: on.id})
    |> Repo.insert!()
  end

  defp areas_of(task),
    do: Repo.all(from(a in Area, where: a.task_id == ^task.id, select: a.path, order_by: a.path))

  defp grants(task) do
    Repo.all(
      from(c in Cycle,
        where: c.task_id == ^task.id and c.role == "ladder" and c.outcome == "areas_granted"
      )
    )
  end

  defp substitutes(task),
    do: Repo.all(from(t in TaskSchema, where: t.replanned_from_id == ^task.id))

  # The road of before, for a task first of its lineage: the planner split it.
  defp assert_replanned!(task, needle, areas_before) do
    assert Repo.get!(TaskSchema, task.id).status == :cancelled
    assert length(substitutes(task)) == 2
    assert Fake.seen(needle) != [], "the planner was asked"
    assert grants(task) == []
    assert areas_of(task) == areas_before
  end

  defp assert_granted!(task, needle, files) do
    granted = Repo.get!(TaskSchema, task.id)
    assert granted.status == :in_progress
    assert granted.attempts == 2, "the rework spends the attempt, as any rework"

    for file <- files, do: assert(file in areas_of(task))

    assert [grant] = grants(task)
    for file <- files, do: assert(grant.report =~ file)
    assert grant.report =~ "the change is one line"

    assert Fake.seen(needle) == [], "the planner was never asked"
    assert substitutes(task) == []
    assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
  end

  # --- 1. the reader ---------------------------------------------------------------------

  describe "1. Plan.declared_blocker/1 reads the `files:` line, and only it" do
    defp with_blocker!(blocker) do
      project = generic_project!("software")
      task = task!(project, %{status: :in_testing, attempts: 1})

      Repo.insert!(
        Cycle.changeset(%Cycle{}, %{
          task_id: task.id,
          number: 1,
          role: "builder",
          outcome: "end_turn",
          report: "Role builder: ok.\n\n---\n\n## summary\ndid it\n\n## blocker\n" <> blocker
        })
      )

      Repo.preload(task, :project)
    end

    test "`kind: scope` + `files: a, b` + text: the list, in order" do
      task = with_blocker!("kind: scope\nfiles: a, b\nthe change is in both")
      assert {:scope, text, ["a", "b"]} = Plan.declared_blocker(task)
      assert text =~ "the change is in both"
    end

    test "`kind: scope` without the line: no files" do
      task = with_blocker!("kind: scope\nneeds src/api.ts, outside my areas")
      assert {:scope, _text, []} = Plan.declared_blocker(task)
    end

    test "`kind: environment` with a `files:` line: the line is ignored" do
      task = with_blocker!("kind: environment\nfiles: a, b\nnpm install times out")
      assert {:environment, _text, []} = Plan.declared_blocker(task)
    end

    test "free text that cites paths, with no `files:` line: no files" do
      task = with_blocker!("the fix needs src/api.ts and lib/b.ex, outside my areas")
      assert {:scope, _text, []} = Plan.declared_blocker(task)
    end
  end

  # --- 2. and 3. the grant ---------------------------------------------------------------

  describe "the grant" do
    test "2. the shape of the T-005: files of `done` tasks join the areas, no planner" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      area!(task, "lib/mine.ex")
      _ = other_task!(task, %{status: :done}, "test/a.test.js")
      _ = other_task!(task, %{status: :done}, "test/b.test.js")

      needle = refused_with!(task, scope(["test/a.test.js", "test/b.test.js"]))

      assert_granted!(task, needle, ["test/a.test.js", "test/b.test.js"])
      assert "lib/mine.ex" in areas_of(task)
    end

    test "3. the shape of the T-007b: a substitute, the file in the areas of a dependent in backlog" do
      origin = task!(generic_project!("software"), %{status: :cancelled})
      {task, _root} = ready_task!([{"it runs", "node bad.js"}], %{replanned_from_id: origin.id})
      dependent = other_task!(task, %{status: :backlog}, "web/BookList.test.tsx")
      depends!(dependent, task)

      needle = refused_with!(task, scope(["web/BookList.test.tsx"]))

      assert_granted!(task, needle, ["web/BookList.test.tsx"])
      refute Repo.get!(TaskSchema, task.id).status == :blocked
    end

    test "3b. a TRANSITIVE dependent in flight does not hold the file either" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      middle = task!(%{id: task.project_id}, %{status: :backlog})
      depends!(middle, task)
      far = other_task!(task, %{status: :backlog}, "web/far.ts")
      depends!(far, middle)

      needle = refused_with!(task, scope(["web/far.ts"]))
      assert_granted!(task, needle, ["web/far.ts"])
    end

    test "3a. a file that does not exist yet (`src/new_file.ex`) is granted as before" do
      {task, root} = ready_task!([{"it runs", "node bad.js"}])
      File.mkdir_p!(Path.join(root, "src"))
      needle = refused_with!(task, scope(["src/new_file.ex"]))
      assert_granted!(task, needle, ["src/new_file.ex"])
    end

    test "3c. a path the areas already cover is dropped; the one outside is granted alone" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      area!(task, "lib/mine.ex")

      needle = refused_with!(task, scope(["lib/mine.ex", "test/a.test.js"]))

      assert_granted!(task, needle, ["test/a.test.js"])
      assert areas_of(task) == ["lib/mine.ex", "test/a.test.js"]
      assert [grant] = grants(task)
      assert grant.report =~ Plan.grant_line(["test/a.test.js"])
    end

    test "3d. six paths, two already in the areas: the four that remain are granted" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      area!(task, "lib/f1.ex")
      area!(task, "lib/f2.ex")
      files = for n <- 1..6, do: "lib/f#{n}.ex"

      needle = refused_with!(task, scope(files))

      outside = for n <- 3..6, do: "lib/f#{n}.ex"
      assert_granted!(task, needle, outside)
      assert areas_of(task) == files
      assert [grant] = grants(task)
      assert grant.report =~ Plan.grant_line(outside)
    end
  end

  # --- 4. the refusals: each one takes the road of before ----------------------------------

  describe "4. a grant refused takes the road of before (replan)" do
    test "a file in the areas of a task in flight with no relation" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      _ = other_task!(task, %{status: :in_progress}, "web/api.ts")

      needle = refused_with!(task, scope(["web/api.ts"]))
      assert_replanned!(task, needle, [])
    end

    test "a file in the areas of a `ready` task that does not depend on this one" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      _ = other_task!(task, %{status: :ready}, "web/api.ts")

      needle = refused_with!(task, scope(["web/api.ts"]))
      assert_replanned!(task, needle, [])
    end

    test "six paths" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      files = for n <- 1..6, do: "lib/f#{n}.ex"

      needle = refused_with!(task, scope(files))
      assert_replanned!(task, needle, [])
    end

    test "a path under `_management/`" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      needle = refused_with!(task, scope(["_management/x"]))
      assert_replanned!(task, needle, [])
    end

    test "a path under `.git`" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      needle = refused_with!(task, scope([".git/config"]))
      assert_replanned!(task, needle, [])
    end

    test "a directory that exists (`src`): an area would cover the whole tree" do
      {task, root} = ready_task!([{"it runs", "node bad.js"}])
      File.mkdir_p!(Path.join(root, "src"))
      needle = refused_with!(task, scope(["src"]))
      assert_replanned!(task, needle, [])
    end

    test "a path that ends in a slash (`src/`)" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      needle = refused_with!(task, scope(["src/"]))
      assert_replanned!(task, needle, [])
    end

    test "a path that leaves the project (`../x`)" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      needle = refused_with!(task, scope(["../x"]))
      assert_replanned!(task, needle, [])
    end

    test "an absolute path" do
      {task, root} = ready_task!([{"it runs", "node bad.js"}])
      needle = refused_with!(task, scope([Path.join(root, "lib/x.ex")]))
      assert_replanned!(task, needle, [])
    end

    test "a second grant on the same task" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      needle = refused_with!(task, scope(["lib/first.ex"]))
      assert_granted!(task, needle, ["lib/first.ex"])

      needle = refused_with!(task, scope(["lib/second.ex"]))

      assert Repo.get!(TaskSchema, task.id).status == :cancelled
      assert length(substitutes(task)) == 2
      assert Fake.seen(needle) != []
      assert length(grants(task)) == 1
      refute "lib/second.ex" in areas_of(task)
    end

    test "the attempts at the ceiling of the ladder" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      _ = build!(task, [blocker_report(scope(["lib/x.ex"]))])

      Repo.get!(TaskSchema, task.id)
      |> Ecto.Changeset.change(attempts: Ladder.max_attempts())
      |> Repo.update!()

      needle = script!([plan_response(2)])
      assert :ok = Worker.execute(task.id, :verifier)
      assert_replanned!(task, needle, [])
    end

    test "every path already in the areas: no grant, the road of before" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      area!(task, "lib/mine.ex")

      needle = refused_with!(task, scope(["lib/mine.ex", "./lib/mine.ex"]))
      assert_replanned!(task, needle, ["lib/mine.ex"])
    end

    test "no `files:` line: the road of before, untouched" do
      {task, _root} = ready_task!([{"it runs", "node bad.js"}])
      needle = refused_with!(task, "kind: scope\nthe fix needs lib/x.ex, outside my areas")
      assert_replanned!(task, needle, [])
    end
  end

  # --- 5. after the grant ------------------------------------------------------------------

  describe "5. after the grant" do
    setup do
      {task, root} = ready_task!([{"it runs", "node bad.js"}])
      area!(task, "lib/mine.ex")
      needle = refused_with!(task, scope(["test/a.test.js"]))
      assert_granted!(task, needle, ["test/a.test.js"])
      %{task: task, root: root}
    end

    test "the rework message says, in one line, which files were granted", %{task: task} do
      needle = build!(task, [report("fixed the test")])

      message = inspect(hd(Fake.seen(needle)).messages)
      assert message =~ "Areas granted"
      assert message =~ "test/a.test.js"
      assert message =~ "the change is one line", "the builder is told the change it described"

      builder_report =
        Repo.one(
          from(c in Cycle,
            where: c.task_id == ^task.id and c.role == "builder",
            order_by: [desc: c.id],
            limit: 1,
            select: c.report
          )
        )

      assert builder_report =~ "Areas granted"
      assert builder_report =~ "test/a.test.js"
    end

    test "the commit that touches the granted file is accepted", %{task: task, root: root} do
      _ = build!(task, [write_block("test/a.test.js", "fixed", "1"), report("fixed")])

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert last_commit_subject(root) =~ task.code
      assert tracked?(root, "HEAD", "test/a.test.js")
    end

    # The `write` tool does not even reach a file outside the areas; one a command left behind
    # (`run`) is what the commit sees, and refuses.
    test "the commit that touches a file NOT granted is still refused", %{task: task, root: root} do
      write(root, "lib/other.ex", "stray")
      _ = build!(task, [write_block("test/a.test.js", "fixed", "1"), report("fixed")])

      refused = Repo.get!(TaskSchema, task.id)
      assert refused.status == :in_progress, "a refused commit is a rework, not a replan"
      refute tracked?(root, "HEAD", "lib/other.ex")
      refute tracked?(root, "HEAD", "test/a.test.js")

      assert Repo.exists?(
               from(c in Cycle,
                 where:
                   c.task_id == ^task.id and c.role == "builder" and
                     c.outcome == "commit_refused"
               )
             )
    end
  end

  # --- 6. the real road, in :worktree ------------------------------------------------------

  describe "6. in :worktree, with a fake provider" do
    setup do
      base = Path.join(System.tmp_dir!(), "grant-wt-#{System.unique_integer([:positive])}")
      File.mkdir_p!(base)
      on_exit(fn -> File.rm_rf(base) end)

      root = git_root!()
      write(root, "lib/b.txt", "broken")

      write(
        root,
        "check.js",
        "const fs = require('fs');\n" <>
          "process.exit(fs.readFileSync('lib/b.txt', 'utf8').trim() === 'fixed' ? 0 : 1)"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "initial"])

      opts = [
        isolation: :worktree,
        worktree_base: base,
        free_mb: fn _ -> {:ok, 100_000} end,
        gate_attempts: 1,
        gate_sleep_ms: 1
      ]

      %{root: root, project: project_at!(root), opts: opts}
    end

    # Five dispatches, each with its own git calls: slow on Windows.
    @tag timeout: 300_000
    test "cycle 1 declares the blocker and is refused; cycle 2 edits the granted file and closes",
         %{root: root, project: project, opts: opts} do
      owner = task!(project, %{status: :done, code: "T-760", title: "b"})
      area!(owner, "lib/b.txt")

      task =
        wt_task!(
          project,
          %{status: :ready, code: "T-761", title: "a"},
          "lib/a.ex",
          "node check.js"
        )

      dependent = task!(project, %{status: :backlog, code: "T-762", title: "after a"})
      area!(dependent, "lib/c.ex")
      depends!(dependent, task)

      blocker = scope(["lib/b.txt"], "check.js reads lib/b.txt; it must say fixed")

      _ =
        build!(task, [write_block("lib/a.ex", "built", "1"), blocker_report(blocker, "2")], opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_testing

      needle = script!([plan_response(2)])
      assert :ok = Worker.execute(task.id, :verifier, opts)
      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert Fake.seen(needle) == []
      assert "lib/b.txt" in areas_of(task)

      _ = build!(task, [write_block("lib/b.txt", "fixed", "1"), report("fixed b")], opts)
      assert Repo.get!(TaskSchema, task.id).status == :in_testing

      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)
      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert tracked?(root, "HEAD", "lib/b.txt")

      script!(approving_reviewer())
      assert :ok = Worker.execute(task.id, :reviewer, opts)

      assert Repo.get!(TaskSchema, task.id).status == :done
      assert Repo.get!(TaskSchema, dependent.id).status == :ready
      assert substitutes(task) == []
    end
  end
end
