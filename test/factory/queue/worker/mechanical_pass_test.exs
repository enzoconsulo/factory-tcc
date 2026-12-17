defmodule Factory.Queue.Worker.MechanicalPassTest do
  @moduledoc """
  The verifier's mechanical pass (`Factory.Queue.Worker.MechanicalPass`): criteria and project
  suite run once, the retry of a refused commit, and the battery the builders wait for.
  """

  # async: false: the sandboxed connection is shared with the processes the dispatch starts
  # (and, in `Factory.Queue.WorkerTest`, with a REAL Oban), which is global to the Repo.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Provider.Fake
  alias Factory.Publishing.Worktree
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.Quota
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task, as: TaskSchema

  describe "execute/2 — the glue between the queue and the real agent" do
    # Swaps the configured provider for the local double and points `test_controller` at this
    # process. Restores everything afterwards so global env does not leak.
    setup do
      provider_before = Application.get_env(:factory, :provider)
      Application.put_env(:factory, :provider, TestProvider)
      Application.put_env(:factory, :test_controller, self())

      on_exit(fn ->
        # The quota-wall modes mark the GLOBAL `Factory.Quota` as hit and pause the Oban
        # queues; rearm so the wall does not leak into later test files. No-op when not hit.
        if Process.whereis(Factory.Quota), do: :ok = Quota.rearm(Factory.Quota)

        case provider_before do
          nil -> Application.delete_env(:factory, :provider)
          module -> Application.put_env(:factory, :provider, module)
        end

        Application.delete_env(:factory, :test_controller)
        Application.delete_env(:factory, :test_mode)
        Application.delete_env(:factory, :test_needle)
        Application.delete_env(:factory, :hang_after_needle)
        Application.delete_env(:factory, :test_reopens_at)
      end)

      :ok
    end

    test "VERIFIER: a failing project suite REJECTS the task and hands the output to the builder" do
      root = python_like_root!("git cat-file -t 0000000000")
      task = task!(project_at!(root), %{status: :in_testing, attempts: 0})
      criterion_with_command!(task, "the repo exists", "git rev-parse --git-dir")

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "criterion_failed"
      assert cycle.report =~ "[implicit]"
      assert cycle.report =~ "git cat-file -t 0000000000"
      assert cycle.report =~ "FAILED"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    # R-N2: a command whose output is not UTF-8 (what `cmd` in pt-BR prints for a missing
    # program, in CP850) rejects the task like any failed criterion; it does not take the gate down.
    test "VERIFIER: a failed criterion whose output is not UTF-8 goes back to the builder with the cycle recorded" do
      root = git_root!()

      write(
        root,
        "bytes.js",
        "process.stdout.write(Buffer.concat([Buffer.from(\"'vitest' n\"), " <>
          "Buffer.from([0xc6]), Buffer.from('o '), Buffer.from([0x82]), " <>
          "Buffer.from(' reconhecido')]));\nprocess.exitCode = 1;\n"
      )

      task = task!(project_at!(root), %{status: :in_testing, attempts: 1})
      criterion_with_command!(task, "the suite runs", "node bytes.js")
      key = {Worker, :exception_walls, task.id, :verifier}
      on_exit(fn -> :persistent_term.erase(key) end)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert :persistent_term.get(key, :gone) == :gone
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "criterion_failed"
      assert String.valid?(cycle.report)
      assert cycle.report =~ "'vitest' n\uFFFDo \uFFFD reconhecido"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})
    end

    test "VERIFIER: a passing project suite approves, and a suite identical to the criterion runs once" do
      root = python_like_root!("git rev-parse --git-dir")
      task = task!(project_at!(root), %{status: :in_testing, attempts: 0})
      criterion_with_command!(task, "the repo exists", "git rev-parse --git-dir")

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      assert cycle.outcome == "approved"
      assert cycle.report =~ "same command already run above"
    end

    test "VERIFIER: no `tests` stage declared means no implicit suite (no guessing from markers)" do
      root = git_root!()
      write(root, "pyproject.toml", "[project]")
      task = task!(project_at!(root), %{status: :in_testing, attempts: 0})
      criterion_with_command!(task, "the repo exists", "git rev-parse --git-dir")

      {:ok, needle} = Fake.start(script: [Fake.response()])
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(task.id, :verifier)

      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert [cycle] = Repo.all(from(c in Cycle, where: c.task_id == ^task.id))
      refute cycle.report =~ "[implicit]"
    end

    test "VERIFIER: the criterion commands and the project suite run ONCE per verification" do
      {task, root} = verifier_task!([{"counts", "node count.js"}, {"it reads well", nil}])

      write(
        root,
        "_management/ci.json",
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => "node suite.js"}]})
      )

      write(root, "package.json", "{}")
      script!(silent_verifier_script())

      assert :ok = Worker.execute(task.id, :verifier)

      assert File.read!(Path.join(root, "count.txt")) == "x\n"
      assert File.read!(Path.join(root, "suite.txt")) == "x\n"
    end
  end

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

    # A `pre-commit` hook in the shared hooks directory (every worktree runs it, as husky's would).
    defp install_hook!(root, body) do
      hook = Path.join(root, ".git/hooks/pre-commit")

      File.write!(
        hook,
        "#!/bin/sh
" <> body
      )

      hook
    end

    defp build_with_write(task, path) do
      {:ok, needle} =
        Fake.start(
          script: [
            Fake.response(
              blocks: [
                %{
                  type: :tool_use,
                  id: "1",
                  name: "write",
                  arguments: %{"path" => path, "content" => "built"}
                }
              ],
              stop_reason: :tool_use
            ),
            Fake.response()
          ]
        )

      Application.put_env(:factory, :test_needle, needle)
      task
    end

    test "a builder commit that git refused is retried by the verifier, which then integrates it",
         %{root: root, project: project, opts: opts, base: base} do
      signal = Path.join(System.tmp_dir!(), "hook-signal-#{System.unique_integer([:positive])}")
      File.write!(signal, "")
      on_exit(fn -> File.rm(signal) end)
      install_hook!(root, "if [ -f \"#{signal}\" ]; then rm \"#{signal}\"; exit 1; fi
exit 0
")

      task =
        wt_task!(
          project,
          %{status: :ready, code: "T-530", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      build_with_write(task, "lib/a.ex")
      assert :ok = Worker.execute(task.id, :builder, opts)

      tree = Worktree.path(project.id, "T-530", base: base)
      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert File.exists?(Path.join(tree, "lib/a.ex"))
      refute File.exists?(signal)
      refute "T-530: add a" in commit_subjects(root, "task/T-530")

      attempts = Repo.get!(TaskSchema, task.id).attempts
      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      done = Repo.get!(TaskSchema, task.id)
      assert done.status == :in_review
      assert done.attempts == attempts
      assert "T-530: add a" in commit_subjects(root, "HEAD")

      assert [cycle] =
               Repo.all(from(c in Cycle, where: c.task_id == ^task.id and c.role == "verifier"))

      assert cycle.report =~ "Commit retried by the verifier"
    end

    test "a commit git keeps refusing is a failed criterion with git's output, never an integration",
         %{root: root, project: project, opts: opts} do
      install_hook!(root, "echo 'lint: x'
exit 1
")

      task =
        wt_task!(
          project,
          %{status: :ready, code: "T-531", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      build_with_write(task, "lib/a.ex")
      assert :ok = Worker.execute(task.id, :builder, opts)
      before = main_head(root)

      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert Repo.get!(TaskSchema, task.id).status == :in_progress
      assert main_head(root) == before

      assert %Cycle{report: report} =
               Repo.one!(from(c in Cycle, where: c.task_id == ^task.id and c.role == "verifier"))

      assert report =~ "lint: x"
      assert report =~ "the work is committed on the task's branch"
      refute report =~ "Integrated into"
    end

    # R-N7 (FAB-407.7), the T-012 of R-M4b: 14 areas, 4 written. The retried commit used to fall
    # on `pathspec 'e2e/projects.spec.ts'` and be the only criterion, with none of the task's run.
    test "areas with no file do not stop the verifier's retried commit; the task's criteria run",
         %{root: root, project: project, opts: opts} do
      specs =
        ~w(auth projects tasks board filters search settings profile members invites labels
           comments archive)

      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-012", title: "e2e specs"},
          "e2e/helpers.ts",
          "ls e2e/helpers.ts e2e/auth.spec.ts"
        )

      Enum.each(specs, &area!(task, "e2e/#{&1}.spec.ts"))

      {:ok, %{root: tree}} = Workspace.for_task(%{task | project: project}, :builder, opts)

      for path <- ~w(e2e/helpers.ts e2e/auth.spec.ts e2e/projects.spec.ts e2e/tasks.spec.ts),
          do: write(tree, path, "written")

      quiet_verifier()
      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert %Cycle{report: report} =
               Repo.one!(from(c in Cycle, where: c.task_id == ^task.id and c.role == "verifier"))

      assert report =~ "Commit retried by the verifier"
      assert report =~ "proof"
      refute report =~ "the work is committed on the task's branch"
      refute report =~ "pathspec"
      assert Repo.get!(TaskSchema, task.id).status == :in_review
      assert "T-012: e2e specs" in commit_subjects(root, "HEAD")
    end

    test "a lock in the tree while the verifier retries the commit is a wall, not a rejection",
         %{project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-532", title: "add a"},
          "lib/a.ex",
          "ls lib/a.ex"
        )

      {:ok, %{root: tree}} = Workspace.for_task(%{task | project: project}, :builder, opts)
      write(tree, "lib/a.ex", "loose")
      plant_lock!(tree)

      assert {:wall, _seconds} = Worker.execute(task.id, :verifier, opts)

      after_wall = Repo.get!(TaskSchema, task.id)
      assert after_wall.status == :in_testing
      assert after_wall.attempts == 0
      assert Repo.all(from(c in Cycle, where: c.task_id == ^task.id)) == []
    end

    # --- FAB-404.4: the battery is one per project, even across worktrees -------------------

    # `tools/hold.js` stands for a port or a database every worktree shares: it takes
    # `<dir>/held` with O_EXCL, keeps it for a few seconds and gives it back; if the file is already
    # there it fails with "held". `<dir>/log` records when each run started and ended.
    defp hold_script!(root, dir) do
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf(dir) end)
      escaped = String.replace(dir, "\\", "/")

      write(root, "tools/hold.js", """
      const fs = require('fs');
      const dir = '#{escaped}';
      let fd;
      try { fd = fs.openSync(dir + '/held', 'wx'); } catch (e) { console.log('held'); process.exit(1); }
      fs.appendFileSync(dir + '/log', 'start ' + Date.now() + '\\n');
      setTimeout(() => {
        fs.appendFileSync(dir + '/log', 'end ' + Date.now() + '\\n');
        fs.closeSync(fd);
        fs.unlinkSync(dir + '/held');
      }, 4000);
      """)

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "hold script"])
      :ok
    end

    defp hold_dir, do: Path.join(System.tmp_dir!(), "hold-#{System.unique_integer([:positive])}")

    defp run_script(program, args) do
      [
        Fake.response(
          blocks: [
            %{
              type: :tool_use,
              id: "1",
              name: "run",
              arguments: %{"program" => program, "args" => args}
            }
          ],
          stop_reason: :tool_use
        ),
        Fake.response()
      ]
    end

    defp wait_until(fun, attempts \\ 300) do
      cond do
        fun.() -> :ok
        attempts == 0 -> flunk("condition never held")
        true -> Process.sleep(50) && wait_until(fun, attempts - 1)
      end
    end

    defp battery_log(dir) do
      dir
      |> Path.join("log")
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(fn line ->
        [kind, at] = String.split(line)
        {String.to_integer(at), kind}
      end)
      |> Enum.sort()
      |> Enum.map(&elem(&1, 1))
    end

    test "FAB-404.4: the verifier's battery and a builder's rehearsal of it never run at once",
         %{root: root, project: project, opts: opts} do
      dir = hold_dir()
      hold_script!(root, dir)

      verified =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-601", title: "add a"},
          "lib/a.ex",
          "node tools/hold.js"
        )

      built!(project, verified, opts, "lib/a.ex", "code")

      builder =
        wt_task!(
          project,
          %{status: :ready, code: "T-602", title: "add b"},
          "lib/b.ex",
          "node tools/hold.js"
        )

      {:ok, needle} = Fake.start(script: run_script("node", ["tools/hold.js"]))
      Application.put_env(:factory, :test_needle, needle)

      rehearsal = Elixir.Task.async(fn -> Worker.execute(builder.id, :builder, opts) end)
      wait_until(fn -> File.exists?(Path.join(dir, "held")) end)

      assert :ok = Worker.execute(verified.id, :verifier, opts)
      assert :ok = Elixir.Task.await(rehearsal, 60_000)

      assert Repo.get!(TaskSchema, verified.id).status == :in_review
      assert battery_log(dir) == ["start", "end", "start", "end"]
      refute inspect(Fake.seen(needle)) =~ "held"
    end

    test "FAB-404.4: a command that is neither a criterion nor the suite does not wait",
         %{project: project, opts: opts} do
      task =
        wt_task!(
          project,
          %{status: :ready, code: "T-603", title: "add b"},
          "lib/b.ex",
          "node tools/touch.js"
        )

      hold_gate!({:battery, project.id}, :exclusive)
      {:ok, needle} = Fake.start(script: run_script("node", ["-e", "console.log(4242)"]))
      Application.put_env(:factory, :test_needle, needle)

      job = Elixir.Task.async(fn -> Worker.execute(task.id, :builder, opts) end)
      assert {:ok, :ok} = Elixir.Task.yield(job, 20_000) || Elixir.Task.shutdown(job)
      assert inspect(Fake.seen(needle)) =~ "4242"
    end

    test "FAB-404.4: past the wait, the tool refuses and the verifier takes a wall",
         %{root: root, project: project, opts: opts} do
      hold_script!(root, hold_dir())

      verified =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-604", title: "add a"},
          "lib/a.ex",
          "node tools/hold.js"
        )

      built!(project, verified, opts, "lib/a.ex", "code")

      builder =
        wt_task!(
          project,
          %{status: :ready, code: "T-605", title: "add b"},
          "lib/b.ex",
          "node tools/hold.js"
        )

      hold_gate!({:battery, project.id}, :exclusive)
      short = Keyword.put(opts, :battery_wait_ms, 100)

      assert {:wall, seconds} = Worker.execute(verified.id, :verifier, short)
      assert seconds > 0
      assert Repo.get!(TaskSchema, verified.id).status == :in_testing

      {:ok, needle} = Fake.start(script: run_script("node", ["tools/hold.js"]))
      Application.put_env(:factory, :test_needle, needle)

      assert :ok = Worker.execute(builder.id, :builder, short)
      assert inspect(Fake.seen(needle)) =~ "battery is running in another task's tree"
    end

    # A `run` stuck past five minutes lets the session's prompt cache (5 min) expire, and the
    # next turn writes the whole context again: a builder waits at most
    # `:builder_battery_wait_ms` and gets the busy refusal; the verifier keeps its long wait.
    defp builder_cap!(ms) do
      before = Application.fetch_env(:factory, :builder_battery_wait_ms)
      Application.put_env(:factory, :builder_battery_wait_ms, ms)

      on_exit(fn ->
        case before do
          {:ok, value} -> Application.put_env(:factory, :builder_battery_wait_ms, value)
          :error -> Application.delete_env(:factory, :builder_battery_wait_ms)
        end
      end)
    end

    test "FAB-404.4: a builder rehearsing the suite waits only its own cap, then is refused",
         %{root: root, project: project, opts: opts} do
      write(
        root,
        "_management/ci.json",
        Jason.encode!(%{"stages" => [%{"name" => "tests", "command" => "node tools/touch.js"}]})
      )

      {:ok, _} = git(root, ["add", "-A"])
      {:ok, %{code: 0}} = git(root, ["commit", "-m", "suite"])

      builder =
        wt_task!(project, %{status: :ready, code: "T-607", title: "add b"}, "lib/b.ex", nil)

      builder_cap!(200)
      hold_gate!({:battery, project.id}, :exclusive)
      {:ok, needle} = Fake.start(script: run_script("node", ["tools/touch.js"]))
      Application.put_env(:factory, :test_needle, needle)

      # Without the cap the builder would wait the verifier's wait (the suite's timeout plus a
      # minute); the whole dispatch, worktree included, fits well inside 30 s.
      job = Elixir.Task.async(fn -> Worker.execute(builder.id, :builder, opts) end)
      assert {:ok, :ok} = Elixir.Task.yield(job, 30_000) || Elixir.Task.shutdown(job)
      assert inspect(Fake.seen(needle)) =~ "battery is running in another task's tree"
    end

    test "FAB-404.4: the builder's cap does not shorten the verifier's wait",
         %{project: project, opts: opts} do
      verified =
        wt_task!(
          project,
          %{status: :in_testing, code: "T-608", title: "add a"},
          "lib/a.ex",
          "node tools/touch.js"
        )

      built!(project, verified, opts, "lib/a.ex", "code")

      # The verifier's wait is well above the cap and above its own setup (~1.6 s under load),
      # so applying the cap (100 ms) to it would show.
      builder_cap!(100)
      hold_gate!({:battery, project.id}, :exclusive)
      wait_ms = 4_000
      long = Keyword.put(opts, :battery_wait_ms, wait_ms)

      started = System.monotonic_time(:millisecond)
      assert {:wall, _} = Worker.execute(verified.id, :verifier, long)

      assert System.monotonic_time(:millisecond) - started >= wait_ms
      assert Repo.get!(TaskSchema, verified.id).status == :in_testing
    end

    test "FAB-404.4: :shared never asks for the battery", %{project: project} do
      name = :"battery_gate_#{System.unique_integer([:positive])}"
      start_supervised!({ProjectGate, name: name})
      test = self()

      holder =
        spawn_link(fn ->
          send(
            test,
            {:held, ProjectGate.enter({:battery, project.id}, :exclusive, server: name)}
          )

          receive do
            :release -> :ok
          end
        end)

      assert_receive {:held, :ok}
      on_exit(fn -> if Process.alive?(holder), do: send(holder, :release) end)

      task =
        wt_task!(project, %{status: :in_testing, code: "T-606"}, "lib/a.ex", "node --version")

      quiet_verifier()

      shared = [isolation: :shared, gate: name, battery_wait_ms: 100]
      assert :ok = Worker.execute(task.id, :verifier, shared)

      assert %{writer: ^holder} =
               ProjectGate.state({:battery, project.id}, server: name)

      assert %{writer: nil, readers: []} =
               ProjectGate.state(project.id, server: name)
    end
  end
end
