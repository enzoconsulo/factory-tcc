defmodule Factory.Queue.Worker.MainlineTest do
  @moduledoc """
  The main line in `:worktree` isolation (`Factory.Queue.Worker.Mainline`): rebase, integration
  by fast-forward, the revert of a refused task and git's failures on the way.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  import ExUnit.CaptureLog

  alias Factory.Provider.Fake
  alias Factory.Publishing.Worktree
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task, as: TaskSchema

  describe "execute/3 — isolation: :worktree" do
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())

      on_exit(fn ->
        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_needle)
      end)

      base = Path.join(System.tmp_dir!(), "worker-wt-#{System.unique_integer([:positive])}")
      File.mkdir_p!(base)
      on_exit(fn -> File.rm_rf(base) end)

      root = git_root!()
      write(root, "lib/config.txt", "fine")
      write(root, "tools/touch.js", "")
      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "initial"])
      project = project_at!(root)

      opts = [
        isolation: :worktree,
        worktree_base: base,
        free_mb: fn _ -> {:ok, 100_000} end,
        gate_attempts: 1,
        gate_sleep_ms: 1
      ]

      %{root: root, project: project, opts: opts, base: base}
    end

    test "the builder writes in its own worktree: the file and the commit are not on the main",
         %{root: root, project: project, opts: opts, base: base} do
      task = wt_task!(project, %{status: :ready, code: "T-501", title: "add a"}, "lib/a.ex", nil)

      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "write",
                  arguments: %{"path" => "lib/a.ex", "content" => "built"}
                }
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :builder, opts)

      tree = Worktree.path(project.id, "T-501", base: base)
      assert File.exists?(Path.join(tree, "lib/a.ex"))
      refute File.exists?(Path.join(root, "lib/a.ex"))
      assert hd(commit_subjects(root, "task/T-501")) == "T-501: add a"
      assert commit_subjects(root, "HEAD") == ["initial"]
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
    end

    test "the verifier approves: the main advances by fast-forward and the report says so",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-502", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert main_head(root) == head(root, "task/T-502")
      assert File.exists?(Path.join(root, "lib/a.ex"))
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "Integrated into"
      assert cycle.report =~ main_head(root)
    end

    test "the verifier rejects: the main does not move and the task goes back to the builder",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-503", title: "add a"},
          "lib/a.ex",
          "ls lib/missing.ex"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      before = main_head(root)
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert main_head(root) == before
      refute File.exists?(Path.join(root, "lib/a.ex"))
    end

    # FAB-405.5 (R-N1), case (b) in `:worktree`: the task wrote the suite's command in its own
    # tree, and it runs no test (Node 24 `node --test test/` with a `test/` directory).
    test "the task that wrote a suite proving nothing goes back to its builder with the output; the main does not move",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-506", title: "the suite"},
          "_management/ci.json",
          "ls _management/ci.json"
        )

      area!(task, "test/")

      suite =
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => "node --test test/"}]})

      tree = built!(project, task, opts, "_management/ci.json", suite)
      write(tree, "test/.keep", "")
      {:ok, _} = git(tree, ["add", "-A"])
      {:ok, %{code: 0}} = git(tree, ["commit", "-m", "T-506: the test directory"])

      before = main_head(root)
      {:ok, needle} = Fake.start(script: [plan_response(2)])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier, opts)

      reloaded = Repo.get!(TaskSchema, task.id)
      assert reloaded.status == :in_progress
      assert reloaded.attempts == 1
      assert main_head(root) == before
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "suite_broken"
      assert cycle.report =~ "node --test test/"
      assert cycle.report =~ "Cannot find module"
      assert Fake.seen(needle) == []
    end

    test "two tasks built from the same main integrate one after the other, linear",
         %{root: root, project: project, opts: opts} do
      a =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-504", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      b =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-505", title: "add b"},
          "lib/b.ex",
          "ls lib/b.ex"
        )

      built!(project, a, opts, "lib/a.ex", "a")
      built!(project, b, opts, "lib/b.ex", "b")
      quiet_verifier()

      assert :ok = Worker.execute(a.id, :verifier, opts)
      assert :ok = Worker.execute(b.id, :verifier, opts)

      assert Repo.get!(TaskSchema, a.id).status == :in_review
      assert Repo.get!(TaskSchema, b.id).status == :in_review
      assert commit_subjects(root, "HEAD") == ["T-505: add b", "T-504: add a", "initial"]
      assert {:ok, %{stdout: merges}} = git(root, ["rev-list", "--merges", "HEAD"])
      assert String.trim(merges) == ""
      assert File.exists?(Path.join(root, "lib/a.ex"))
      assert File.exists?(Path.join(root, "lib/b.ex"))
    end

    test "a task that passes alone but fails on top of the integrated one never reaches the main",
         %{root: root, project: project, opts: opts} do
      a =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-506", title: "break config"},
          "lib/config.txt",
          "ls lib/config.txt"
        )

      b =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-507", title: "add b"},
          "lib/b.ex",
          "grep -q fine lib/config.txt"
        )

      built!(project, a, opts, "lib/config.txt", "bad")
      built!(project, b, opts, "lib/b.ex", "b")
      quiet_verifier()

      assert :ok = Worker.execute(a.id, :verifier, opts)
      integrated = main_head(root)
      assert :ok = Worker.execute(b.id, :verifier, opts)

      assert Repo.get!(TaskSchema, b.id).status == :in_progress
      assert main_head(root) == integrated
      assert hd(commit_subjects(root, "HEAD")) == "T-506: break config"
      refute File.exists?(Path.join(root, "lib/b.ex"))
    end

    test "management files saved on the main during the verification do not stop the integration",
         %{root: root, project: project, opts: opts} do
      loose = Path.join(root, "_management/tasks/T-099-loose.md")

      write(
        root,
        "tools/touch.js",
        "const fs = require('fs');\n" <>
          "fs.mkdirSync(require('path').dirname(#{Jason.encode!(loose)}), {recursive: true});\n" <>
          "fs.writeFileSync(#{Jason.encode!(loose)}, 'loose');\n"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the writer"])

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-508", title: "add a"},
          "lib/a.ex",
          "node tools/touch.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert {:ok, %{code: 0}} = git(root, ["merge-base", "--is-ancestor", "task/T-508", "HEAD"])
      assert File.exists?(Path.join(root, "lib/a.ex"))
      assert File.exists?(loose)
      assert "chore(management): sync" in commit_subjects(root, "HEAD")
    end

    test "by-products of the first verification do not fail the second one for integration",
         %{root: root, project: project, opts: opts} do
      write(
        root,
        "tools/dirty.js",
        "const fs = require('fs');\n" <>
          "fs.appendFileSync('lib/config.txt', 'rewritten\\n');\n" <>
          "fs.writeFileSync('cache.bin', 'x');\n" <>
          "process.exit(1);\n"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the dirtier"])

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-510", title: "add a"},
          "lib/a.ex",
          "node tools/dirty.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)
      assert Repo.get!(TaskSchema, task.id).status == :in_progress

      task |> Ecto.Changeset.change(status: :in_testing, attempts: 2) |> Repo.update!()
      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      cycles = Repo.all(from(c in Cycle, where: c.task_id == ^task.id, order_by: c.id))
      assert [first, second] = Enum.take(cycles, -2)
      assert first.report =~ "node tools/dirty.js"
      assert second.report =~ "node tools/dirty.js"
      refute second.report =~ "integrates with the main branch"
    end

    test "a rebase conflict in the verifier rejects with the files; the next builder restarts",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-511", title: "edit config"},
          "lib/config.txt",
          "ls lib/config.txt"
        )

      built!(project, task, opts, "lib/config.txt", "mine")
      write(root, "lib/config.txt", "theirs")
      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "main edits config"])
      before = main_head(root)
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert main_head(root) == before
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "integrates with the main branch"
      assert cycle.report =~ "lib/config.txt"
      refute cycle.report =~ "ls lib/config.txt"

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)
      assert :ok = Worker.execute(task.id, :builder, opts)

      assert {:ok, %{code: 0}} =
               git(root, ["rev-parse", "--verify", "refs/heads/task/T-511-conflict-1"])
    end

    defp review_cycle(task) do
      Repo.one!(from(c in Cycle, where: c.task_id == ^task.id and c.role == "reviewer"))
    end

    test "the verifier integrates, the reviewer refuses: the main is reverted and the branch keeps the code as its base",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-541", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      built!(project, task, opts, "lib/a.ex", "refused code")
      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)
      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert tracked?(root, "HEAD", "lib/a.ex")

      refuse!(task, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      refute tracked?(root, "HEAD", "lib/a.ex")
      refute File.exists?(Path.join(root, "lib/a.ex"))
      assert hd(commit_subjects(root, "HEAD")) == "Revert T-541: the reviewer refused it"
      # The rework's base: the main without the code, plus one commit that applies it again.
      assert tracked?(root, "task/T-541", "lib/a.ex")
      assert head(root, "task/T-541~1") == main_head(root)
      assert review_cycle(task).report =~ "Reverted from"

      # The rework starts there: the builder's tree is on top of the main, with the code.
      {:ok, %{root: tree}} = Workspace.for_task(%{task | project: project}, :builder, opts)
      assert File.read!(Path.join(tree, "lib/a.ex")) == "refused code"
    end

    test "a revert that conflicts with later work leaves the main marked and the task in rework",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-545", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      built!(project, task, opts, "lib/a.ex", "refused code")
      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      # Later work on the main built on the same lines.
      write(root, "lib/a.ex", "refused code, then improved")
      {:ok, %{code: 0}} = git(root, ["commit", "-am", "T-546: improve a"])

      refuse!(task, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert File.read!(Path.join(root, "lib/a.ex")) == "refused code, then improved"
      refute Enum.any?(commit_subjects(root, "HEAD"), &String.starts_with?(&1, "Revert"))
      assert head(root, "refs/factory/refused/T-545") == head(root, "task/T-545")
      assert review_cycle(task).report =~ "conflicts on"
    end

    # --- R-W2b: the revert advances the main only with the suite green on it ---------------------

    # The T-1 of the card integrates `lib/util.txt`; the T-2, born after it, integrates
    # `lib/report.txt`. Then the project declares its suite (`_management/ci.json`, committed on
    # the main after both, so neither verification ran it).
    defp two_integrated!(project, root, opts, suite) do
      util =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-561", title: "add util"},
          "lib/util.txt",
          "ls lib/util.txt"
        )

      built!(project, util, opts, "lib/util.txt", "formatDate")
      quiet_verifier()
      assert :ok = Worker.execute(util.id, :verifier, opts)

      report =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-562", title: "add report"},
          "lib/report.txt",
          "ls lib/report.txt"
        )

      built!(project, report, opts, "lib/report.txt", "uses formatDate")
      quiet_verifier()
      assert :ok = Worker.execute(report.id, :verifier, opts)

      assert Enum.map([util, report], &Repo.get!(TaskSchema, &1.id).status) ==
               [:in_review, :in_review]

      declare_suite!(root, suite)
      util
    end

    defp declare_suite!(root, command) do
      write(
        root,
        "_management/ci.json",
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => command}]})
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "chore(management): the suite"])
    end

    defp ref?(root, ref) do
      match?({:ok, %{code: 0}}, git(root, ["rev-parse", "--verify", "--quiet", ref]))
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: a revert the suite fails on leaves the main as it is, marked, and the task in rework",
         %{root: root, project: project, opts: opts} do
      util = two_integrated!(project, root, opts, "test -f lib/util.txt")
      to = head(root, "refs/factory/integrated/T-561/to")

      refuse!(util, opts)

      assert Repo.get!(TaskSchema, util.id).status == :in_progress
      assert tracked?(root, "HEAD", "lib/util.txt")
      assert tracked?(root, "HEAD", "lib/report.txt")
      refute Enum.any?(commit_subjects(root, "HEAD"), &String.starts_with?(&1, "Revert"))
      assert head(root, "refs/factory/refused/T-561") == to
      # The rework starts from the code the main holds.
      assert head(root, "task/T-561") == to
      assert review_cycle(util).report =~ "test -f lib/util.txt"
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: a revert the suite passes on reaches the main and forgets the range",
         %{root: root, project: project, opts: opts} do
      util = two_integrated!(project, root, opts, "test -f lib/report.txt")

      refuse!(util, opts)

      assert Repo.get!(TaskSchema, util.id).status == :in_progress
      refute tracked?(root, "HEAD", "lib/util.txt")
      assert tracked?(root, "HEAD", "lib/report.txt")
      assert hd(commit_subjects(root, "HEAD")) == "Revert T-561: the reviewer refused it"
      refute ref?(root, "refs/factory/integrated/T-561/from")
      refute ref?(root, "refs/factory/integrated/T-561/to")
      refute ref?(root, "refs/factory/refused/T-561")
      assert head(root, "task/T-561~1") == main_head(root)
      assert tracked?(root, "task/T-561", "lib/util.txt")
      assert review_cycle(util).report =~ "Reverted from"
    end

    # The seam: the suite itself integrates a T-3 on the main (a commit of code) the first
    # `moves` times it runs, as a verifier would while the revert's battery is out of the gate.
    defp seam!(root, base, moves) do
      counter = Path.join(base, "seam-#{System.unique_integer([:positive])}.count")

      write(
        root,
        "tools/seam.js",
        """
        const fs = require('fs');
        const path = require('path');
        const { execFileSync } = require('child_process');
        const root = #{Jason.encode!(root)};
        const counter = #{Jason.encode!(counter)};
        const n = fs.existsSync(counter) ? Number(fs.readFileSync(counter, 'utf8')) : 0;
        fs.writeFileSync(counter, String(n + 1));
        if (n < #{moves}) {
          const file = 'lib/t3-' + n + '.txt';
          fs.writeFileSync(path.join(root, file), 't3');
          execFileSync('git', ['-C', root, 'add', file]);
          execFileSync('git', ['-C', root, 'commit', '-q', '-m', 'T-563: integrated meanwhile']);
        }
        """
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the seam"])
      counter
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: the main moved in code during the battery: a second round proves and reverts on the new head",
         %{root: root, project: project, opts: opts, base: base} do
      counter = seam!(root, base, 1)
      util = two_integrated!(project, root, opts, "node tools/seam.js")

      refuse!(util, opts)

      assert File.read!(counter) == "2"
      assert hd(commit_subjects(root, "HEAD")) == "Revert T-561: the reviewer refused it"
      assert tracked?(root, "HEAD", "lib/t3-0.txt")
      refute tracked?(root, "HEAD", "lib/util.txt")
      refute ref?(root, "refs/factory/refused/T-561")
      assert head(root, "task/T-561~1") == main_head(root)
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: the main moved in code in both rounds: it keeps the refused work, marked",
         %{root: root, project: project, opts: opts, base: base} do
      counter = seam!(root, base, 99)
      util = two_integrated!(project, root, opts, "node tools/seam.js")
      to = head(root, "refs/factory/integrated/T-561/to")

      refuse!(util, opts)

      assert File.read!(counter) == "2"
      assert Repo.get!(TaskSchema, util.id).status == :in_progress
      assert tracked?(root, "HEAD", "lib/util.txt")
      assert tracked?(root, "HEAD", "lib/t3-1.txt")
      refute Enum.any?(commit_subjects(root, "HEAD"), &String.starts_with?(&1, "Revert"))
      assert head(root, "refs/factory/refused/T-561") == to
      assert head(root, "task/T-561") == to
      assert review_cycle(util).report =~ "moved"
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: the gate busy at the revert settles the verdict in the same job: no wall, one reviewer session",
         %{root: root, project: project, opts: opts} do
      util = two_integrated!(project, root, opts, "test -f lib/report.txt")
      test = self()
      project_id = project.id

      # The gate is taken while the reviewer's session is in flight, as another job would.
      responder = fn _request ->
        if Process.get(:gate_taken) != true do
          Process.put(:gate_taken, true)
          caller = self()

          holder =
            spawn(fn ->
              send(caller, {:held, ProjectGate.enter(project_id, :exclusive)})

              receive do
                :release -> ProjectGate.leave(project_id)
              end
            end)

          assert_receive {:held, :ok}, 5_000
          send(test, {:holder, holder})
        end

        :script
      end

      {:ok, needle} = Fake.start(script: refusing_reviewer(), responder: responder)
      Application.put_env(:factory, :test_needle, needle)

      result = Worker.execute(util.id, :reviewer, opts)

      assert_received {:holder, holder}
      send(holder, :release)

      assert result == :ok
      assert length(Fake.seen(needle)) == 2
      assert Repo.get!(TaskSchema, util.id).status == :in_progress
      assert review_cycle(util).report =~ "gate"
      assert tracked?(root, "HEAD", "lib/util.txt")
      assert ref?(root, "refs/factory/refused/T-561")
    end

    # Two builds, two verifications and a review: slow on Windows under load, not stuck.
    @tag timeout: 240_000
    test "R-W2b: the mark has a reader: the delivery package fails while the refused task is not done",
         %{root: root, project: project, opts: opts} do
      util = two_integrated!(project, root, opts, "test -f lib/util.txt")
      refuse!(util, opts)
      assert ref?(root, "refs/factory/refused/T-561")

      util |> Ecto.Changeset.change(status: :blocked) |> Repo.update!()

      assert {:failed, problems} = Factory.Delivery.check(root)
      assert %{detail: detail} = Enum.find(problems, &(&1.item == :refused))
      assert detail =~ "the main holds work the reviewer refused: T-561"

      # The rework went through again (the cycle numbers follow the attempts).
      util |> Ecto.Changeset.change(status: :in_review, attempts: 2) |> Repo.update!()
      {:ok, needle} = Fake.start(script: approving_reviewer())
      Application.put_env(:factory, :test_needle, needle)
      assert :ok = Worker.execute(util.id, :reviewer, opts)
      assert Repo.get!(TaskSchema, util.id).status == :done

      refute ref?(root, "refs/factory/refused/T-561")
      refute ref?(root, "refs/factory/integrated/T-561/from")
      refute ref?(root, "refs/factory/integrated/T-561/to")

      refute Enum.any?(
               case Factory.Delivery.check(root) do
                 :ok -> []
                 {:failed, problems} -> problems
               end,
               &(&1.item == :refused)
             )
    end

    test "a git failure in the verifier's rebase is a wall: no rejection, no cycle, no attempt",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-520", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      tree = built!(project, task, opts, "lib/a.ex", "code")
      main_moves!(root)
      plant_lock!(tree)
      before = Repo.get!(TaskSchema, task.id)

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier, opts)

      after_wall = Repo.get!(TaskSchema, task.id)
      assert after_wall.status == :in_testing
      assert after_wall.attempts == before.attempts
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
    end

    test "a stale index.lock left by a killed git does not stop the integration",
         %{root: root, project: project, opts: opts} do
      # The "killed git" leaves its lock while the battery runs: after the dispatch is prepared,
      # before the integration, so only the integration's own cleanup can save the volta.
      lock = plant_lock!(root)
      File.rm!(lock)

      write(
        root,
        "tools/kill.js",
        "const fs = require('fs'); const old = Date.now() / 1000 - 900;\n" <>
          "fs.writeFileSync(#{Jason.encode!(lock)}, ''); fs.utimesSync(#{Jason.encode!(lock)}, old, old);\n"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the killer"])

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-525", title: "add a"},
          "lib/a.ex",
          "node tools/kill.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert {:ok, %{stdout: log}} = git(root, ["log", "HEAD", "--format=%s"])
      assert log =~ "T-525"
      refute File.exists?(lock)
    end

    test "a recent index.lock is left alone and the volta is a wall",
         %{root: root, project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-526", title: "add a"},
          "lib/a.ex",
          "node --version"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()
      lock = plant_lock!(root)

      assert {:wall, _} = Worker.execute(task.id, :verifier, opts)
      assert File.exists?(lock)
    end

    test "a gate busy for a while does not send an approved verification back to the queue",
         %{root: root, project: project, opts: opts} do
      counter = Path.join(System.tmp_dir!(), "suite-runs-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm(counter) end)

      write(
        root,
        "tools/count.js",
        "require('fs').appendFileSync(#{Jason.encode!(counter)}, 'run\\n');\n"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the counter"])

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-522", title: "add a"},
          "lib/a.ex",
          "node tools/count.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      holder =
        spawn(fn ->
          :ok = ProjectGate.enter(project.id, :shared)
          Process.sleep(400)
          ProjectGate.leave(project.id)
        end)

      Process.sleep(50)
      assert Process.alive?(holder)

      patient = Keyword.merge(opts, gate_attempts: 200, gate_sleep_ms: 20)
      assert :ok = Worker.execute(task.id, :verifier, patient)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert counter |> File.read!() |> String.split("\n", trim: true) |> length() == 1
    end

    # R-Z26: the main moves in code between the verifier's session and its fast-forward, as a
    # reviewer's revert does from the other queue. The criterion is the mover (`mover!/5`).
    defp moving_task!(project, code, area) do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: code, title: "add a"},
          area,
          "node tools/move.js"
        )

      quiet_verifier()
      {task, Application.get_env(:factory, :test_needle)}
    end

    # The verifier's session runs even though the machine alone decides: the double counts it.
    defp with_session(opts), do: Keyword.put(opts, :verifier_agent, :always)

    @reprove_note "the main had moved in code outside the task's files: rebased and the " <>
                    "mechanical pass repeated, no new session"

    test "R-Z26 a: the main moved in code outside the task's files: integrated without a new session",
         %{root: root, project: project, opts: opts, base: base} do
      counter = mover!(root, base, "other.txt", [0])
      {task, needle} = moving_task!(project, "T-591", "lib/a.ex")
      built!(project, task, opts, "lib/a.ex", "code")

      assert :ok = Worker.execute(task.id, :verifier, with_session(opts))

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert length(Fake.seen(needle)) == 1
      assert runs(counter) == 2
      assert tracked?(root, "HEAD", "other.txt")
      assert tracked?(root, "HEAD", "lib/a.ex")
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ @reprove_note
    end

    # The task changes the first line of `lib/config.txt`; the mover, the last one.
    defp crossing!(root, base, project, opts, code, moves) do
      lines = Enum.map_join(1..10, "\n", &"line #{&1}")
      write(root, "lib/config.txt", lines)
      counter = mover!(root, base, "lib/config.txt", moves)
      {task, needle} = moving_task!(project, code, "lib/config.txt")
      built!(project, task, opts, "lib/config.txt", String.replace(lines, "line 1\n", "task\n"))
      {task, counter, needle}
    end

    test "R-Z26 b: the main moved in a file the task changes: a counted wall naming it, one pass",
         %{root: root, project: project, opts: opts, base: base} do
      {task, counter, _needle} = crossing!(root, base, project, opts, "T-592", [0])

      {result, log} = with_log(fn -> Worker.execute(task.id, :verifier, opts) end)

      assert result == {:wall, 5}
      assert integration_walls(task) == 1

      assert log =~
               "the integration hit a wall: the main moved in files the task changes: " <>
                 "lib/config.txt"

      assert runs(counter) == 1
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
    end

    test "R-Z26 c: the main's commit breaks the criterion after the rebase: a counted wall, the task untouched",
         %{root: root, project: project, opts: opts, base: base} do
      # Every run after the first fails: a failed criterion is run again before it counts.
      mover!(root, base, "other.txt", [0], Enum.to_list(1..9))
      {task, _needle} = moving_task!(project, "T-593", "lib/a.ex")
      built!(project, task, opts, "lib/a.ex", "code")
      before = Repo.get!(TaskSchema, task.id)

      {result, log} = with_log(fn -> Worker.execute(task.id, :verifier, opts) end)

      assert result == {:wall, 5}
      assert integration_walls(task) == 1
      assert log =~ "the integration hit a wall: the mechanical pass"
      after_wall = Repo.get!(TaskSchema, task.id)
      assert {after_wall.status, after_wall.attempts} == {:in_testing, before.attempts}
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
      refute tracked?(root, "HEAD", "lib/a.ex")
    end

    test "R-Z26 d: the main moves in code again during the repeated pass: a counted wall, one round",
         %{root: root, project: project, opts: opts, base: base} do
      counter = mover!(root, base, "other.txt", [0, 1])
      {task, needle} = moving_task!(project, "T-594", "lib/a.ex")
      built!(project, task, opts, "lib/a.ex", "code")

      {result, log} = with_log(fn -> Worker.execute(task.id, :verifier, with_session(opts)) end)

      assert result == {:wall, 5}
      assert integration_walls(task) == 1
      assert runs(counter) == 2
      assert length(Fake.seen(needle)) == 1
      assert log =~ "the main moved in code again"
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      refute tracked?(root, "HEAD", "lib/a.ex")
    end

    # Six builds of the same verification on Windows: slow, not stuck.
    @tag timeout: 240_000
    test "R-Z26 e: six walls in a row of case b block the task with what kept it out",
         %{root: root, project: project, opts: opts, base: base} do
      {task, _counter, _needle} =
        crossing!(root, base, project, opts, "T-597", Enum.to_list(0..9))

      for _ <- 1..5 do
        assert {:wall, 5} = Worker.execute(task.id, :verifier, opts)
        quiet_verifier()
      end

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :blocked
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.report =~ "the integration did not go through (5 walls in a row)"
      assert cycle.report =~ "the main moved"
      refute cycle.report =~ "git kept failing"
    end

    test "R-Z26 f: a fast-forward that runs out of catch-ups is a counted wall, with a log",
         %{root: root, project: project, opts: opts} do
      loose = Path.join(root, "_management/tasks/T-099-loose.md")

      write(
        root,
        "tools/touch.js",
        "const fs = require('fs');\n" <>
          "fs.mkdirSync(require('path').dirname(#{Jason.encode!(loose)}), {recursive: true});\n" <>
          "fs.writeFileSync(#{Jason.encode!(loose)}, 'loose');\n"
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "the writer"])

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-590", title: "add a"},
          "lib/a.ex",
          "node tools/touch.js"
        )

      built!(project, task, opts, "lib/a.ex", "code")
      quiet_verifier()

      {result, log} =
        with_log(fn ->
          Worker.execute(task.id, :verifier, Keyword.put(opts, :integration_attempts, 0))
        end)

      assert result == {:wall, 5}
      assert integration_walls(task) == 1
      assert log =~ "the integration hit a wall: the main kept moving"
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
    end
  end
end
