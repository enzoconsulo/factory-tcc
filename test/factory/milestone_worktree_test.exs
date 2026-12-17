defmodule Factory.MilestoneWorktreeTest do
  @moduledoc """
  Milestone of the worktree isolation: three tasks in parallel, each in its own worktree, and the
  main branch never red.

  Everything real except the model: a git repository, `isolation: :worktree`, an Oban instance of
  its own with `builder: 3, verifier: 1, reviewer: 1`, real agent processes, real `node` commands
  as the project's suite and the tasks' criteria. The provider is a scripted double
  (`MilestoneProvider`): the test decides what each agent writes, and PARKS it where the scenario
  needs ("three in flight at once" is a rendezvous, never a `sleep`).

  The project's suite (`check.js`) fails when a `<letter>.txt` file does not hold its own letter
  or when `value.txt` is neither `old` nor `new`. Its criterion commands (`tools/expect.js`) are
  what a task's author wrote.

  async: false: the application settings (`:isolation`, `:provider`) and the global agents
  supervisor are shared.
  """

  use Factory.DataCase, async: false

  @moduletag :capture_log
  @moduletag timeout: 180_000

  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Projects.Project
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Worker
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task
  alias Factory.Tools.Command

  defmodule MilestoneProvider do
    @moduledoc false
    @behaviour Factory.Provider

    alias Factory.Provider.Fake

    # The task is told by its tree: `<base>/<project>/<code>`.
    @impl Factory.Provider
    def chat(request, opts) do
      root = Keyword.fetch!(opts, :root)
      code = Path.basename(root)
      step = if length(request.messages) <= 1, do: :first, else: :after_tool
      context = %{role: request.role, code: code, step: step, root: root}

      case Application.fetch_env!(:factory, :milestone_script).(context) do
        {:write, path, content} ->
          {:ok,
           Fake.response(
             blocks: [
               %{
                 type: :tool_use,
                 id: "1",
                 name: "write",
                 arguments: %{"path" => path, "content" => content}
               }
             ],
             stop_reason: :tool_use
           )}

        {:text, text} ->
          {:ok, Fake.response(blocks: [%{type: :text, text: text}])}
      end
    end
  end

  @suite """
  const fs = require('fs');
  const bad = [];
  for (const name of fs.readdirSync('.')) {
    const letter = /^([a-z])\\.txt$/.exec(name);
    if (letter && fs.readFileSync(name, 'utf8') !== letter[1]) bad.push(name);
    if (name === 'value.txt' && !['old', 'new'].includes(fs.readFileSync(name, 'utf8'))) bad.push(name);
  }
  if (bad.length) { console.error('suite red: ' + bad.join(', ')); process.exit(1); }
  """

  @expect """
  const fs = require('fs');
  const [, , file, wanted] = process.argv;
  const found = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '(missing)';
  if (found !== wanted) { console.error(file + ' is ' + found + ', wanted ' + wanted); process.exit(1); }
  """

  @ci """
  {"stages": [{"name": "tests", "command": "node check.js"}]}
  """

  defp unique, do: System.unique_integer([:positive])

  defp code("a"), do: "T-001"
  defp code("b"), do: "T-002"
  defp code("c"), do: "T-003"

  defp git(root, args), do: Command.run(root, "git", args)

  defp git!(root, args) do
    {:ok, %{code: 0, stdout: out}} = git(root, args)
    String.trim(out)
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp commit_subjects(root), do: git!(root, ["log", "--pretty=%s"]) |> String.split(~r/\r?\n/)

  setup do
    base = Path.join(System.tmp_dir!(), "ms-wt-#{unique()}")
    root = Path.join(System.tmp_dir!(), "ms-wt-root-#{unique()}")
    File.mkdir_p!(base)
    File.mkdir_p!(root)

    on_exit(fn ->
      File.rm_rf(base)
      File.rm_rf(root)
    end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Test Factory"])
    write(root, "check.js", @suite)
    write(root, "tools/expect.js", @expect)
    write(root, "_management/ci.json", @ci)
    write(root, "value.txt", "old")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "initial"])

    project =
      %Project{}
      |> Project.changeset(%{name: "milestone-#{unique()}", path: root})
      |> Repo.insert!()

    before =
      for key <- [:isolation, :worktree_root, :worktree_min_free_mb, :provider, :verify_batch],
          do: {key, Application.fetch_env(:factory, key)}

    Application.put_env(:factory, :isolation, :worktree)
    Application.put_env(:factory, :worktree_root, base)
    Application.put_env(:factory, :worktree_min_free_mb, 1)
    Application.put_env(:factory, :provider, MilestoneProvider)

    # The milestone runs the verification lot too: tasks that reach `in_testing` together are verified together.
    Application.put_env(:factory, :verify_batch, 8)

    on_exit(fn ->
      Application.delete_env(:factory, :milestone_script)

      for {key, previous} <- before do
        case previous do
          {:ok, value} -> Application.put_env(:factory, key, value)
          :error -> Application.delete_env(:factory, key)
        end
      end
    end)

    oban = :"oban_milestone_#{unique()}"

    start_supervised!(
      {Oban,
       name: oban,
       repo: Repo,
       testing: :disabled,
       notifier: Oban.Notifiers.PG,
       peer: Oban.Peers.Global,
       plugins: [],
       poll_interval: 50,
       shutdown_grace_period: 0,
       queues: [builder: 3, verifier: 1, reviewer: 1]},
      restart: :temporary
    )

    {:ok, counter} = Agent.start_link(fn -> %{} end)

    %{root: root, base: base, project: project, oban: oban, counter: counter}
  end

  # --- tasks ---------------------------------------------------------------------------------

  # A task that writes `file` with `content` and proves it with `node tools/expect.js`.
  defp task!(project, code, file, opts) do
    task =
      %Task{}
      |> Task.changeset(%{
        project_id: project.id,
        code: code,
        title: "write #{file}",
        status: Keyword.get(opts, :status, :ready)
      })
      |> Repo.insert!()

    Repo.insert!(%Area{task_id: task.id, path: file})

    {proof_file, proof_content} = Keyword.get(opts, :proof, {file, opts[:content]})

    Repo.insert!(%Criterion{
      task_id: task.id,
      text: "#{proof_file} holds #{proof_content}",
      command: "node tools/expect.js #{proof_file} #{proof_content}",
      level: :executed
    })

    for dependency <- Keyword.get(opts, :after, []) do
      Repo.insert!(%Dependency{task_id: task.id, depends_on_id: dependency.id})
    end

    task
  end

  defp letter_task!(project, code, letter, opts \\ []) do
    task!(project, code, "#{letter}.txt", [{:content, letter} | opts])
  end

  # What every agent does unless the test says otherwise.
  defp default(%{role: "builder", step: :first} = ctx, files) do
    {path, content} = Map.fetch!(files, ctx.code)
    {:write, path, content}
  end

  defp default(%{role: "builder"}, _files), do: {:text, "built"}
  defp default(%{role: "reviewer"}, _files), do: {:text, "[conformance] conforming\nNo findings."}
  defp default(_ctx, _files), do: {:text, "checked"}

  defp script!(files, hook) do
    Application.put_env(:factory, :milestone_script, fn ctx ->
      hook.(ctx)
      default(ctx, files)
    end)
  end

  # The n-th time `key` is hit (1 for the first).
  defp hit(counter, key) do
    Agent.get_and_update(counter, fn state ->
      n = Map.get(state, key, 0) + 1
      {n, Map.put(state, key, n)}
    end)
  end

  # Parks the calling agent until the test releases it. The rendezvous is the message: the agent
  # announces itself with its pid and waits for `:release`.
  defp park(test, tag) do
    send(test, {:parked, tag, self()})

    receive do
      :release -> :ok
    after
      60_000 -> raise "parked agent #{inspect(tag)} was never released"
    end
  end

  defp release(pid), do: send(pid, :release)

  defp collect_parked(tags) do
    Map.new(tags, fn tag ->
      assert_receive {:parked, ^tag, pid}, 30_000
      {tag, pid}
    end)
  end

  defp enqueue(oban, task), do: Oban.insert!(oban, Worker.new_job(task.id, :builder))

  defp status(task), do: Repo.get!(Task, task.id).status

  defp await(condition, label, attempts \\ 1_500) do
    cond do
      condition.() -> :ok
      attempts <= 0 -> flunk("did not happen in time: #{label}")
      true -> Process.sleep(20) && await(condition, label, attempts - 1)
    end
  end

  defp await_done(tasks, label \\ "tasks done") do
    await(fn -> Enum.all?(tasks, &(status(&1) == :done)) end, label)
  end

  # --- what must hold at the end ---------------------------------------------------------------

  # The main only ever pointed at commits of its (linear) history: if every one of them passes the
  # suite, it was never red. Each commit is exported (`git archive`, read-only: the repository is
  # still being written by the queue) and the suite runs on the copy.
  defp assert_history_green(root, base) do
    commits = git!(root, ["rev-list", "--reverse", "HEAD"]) |> String.split(~r/\r?\n/)
    assert git!(root, ["rev-list", "--merges", "HEAD"]) == ""

    for commit <- commits do
      scratch = Path.join(base, "scratch-#{unique()}")
      tar = scratch <> ".tar"
      File.mkdir_p!(scratch)
      git!(root, ["archive", "--format=tar", "-o", tar, commit])
      :ok = :erl_tar.extract(String.to_charlist(tar), [{:cwd, String.to_charlist(scratch)}])
      result = Command.run(scratch, "node", ["check.js"])
      File.rm_rf!(scratch)
      File.rm!(tar)
      assert {:ok, %{code: 0}} = result, "the suite is red at #{commit}"
    end
  end

  defp assert_nothing_left(root) do
    assert {:ok, [%{path: main}]} = Worktree.list(root)
    assert Path.expand(main) == Path.expand(root)
    await(fn -> git!(root, ["branch", "--list", "task/*"]) == "" end, "task branches gone")
    :ok
  end

  describe "three tasks in parallel, each in its own worktree" do
    test "the three builders are in flight together, each passes verifier and reviewer, " <>
           "the main gets three linear commits and the suite passes on it",
         %{root: root, base: base, project: project, oban: oban, counter: counter} do
      test = self()
      tasks = for letter <- ~w(a b c), do: letter_task!(project, code(letter), letter)
      files = Map.new(~w(a b c), &{code(&1), {"#{&1}.txt", &1}})

      script!(files, fn ctx ->
        if ctx.role == "builder" and ctx.step == :first and hit(counter, {ctx.code, :first}) == 1,
          do: park(test, ctx.code)
      end)

      Enum.each(tasks, &enqueue(oban, &1))

      # The rendezvous: every builder announced itself and none was released yet, so the three
      # were in flight at the same moment, each in a worktree of its own.
      parked = collect_parked(["T-001", "T-002", "T-003"])
      ids = Enum.map(tasks, & &1.id)

      in_flight =
        Enum.filter(AgentSupervisor.list(), &(&1.role == :builder and &1.task_id in ids))

      assert length(in_flight) == 3

      trees = for code <- Map.keys(parked), do: Worktree.path(project.id, code, base: base)
      assert Enum.all?(trees, &File.dir?/1)
      assert length(Enum.uniq(trees)) == 3

      Enum.each(parked, fn {_code, pid} -> release(pid) end)
      await_done(tasks)

      assert Enum.sort(commit_subjects(root)) ==
               Enum.sort([
                 "initial",
                 "T-001: write a.txt",
                 "T-002: write b.txt",
                 "T-003: write c.txt"
               ])

      assert_history_green(root, base)
      assert {:ok, %{code: 0}} = Command.run(root, "node", ["check.js"])

      # Case 5: nothing of a finished task is left.
      await(fn -> match?({:ok, [_]}, Worktree.list(root)) end, "worktrees swept")
      assert_nothing_left(root)
    end
  end

  describe "the main is never red" do
    test "a task that passed on the old main is rejected on top of the one integrated meanwhile",
         %{root: root, base: base, project: project, oban: oban, counter: counter} do
      test = self()
      a = task!(project, "T-001", "value.txt", content: "new")
      # B was proven against the old value, in an area of its own.
      b = task!(project, "T-002", "b.txt", content: "b", proof: {"value.txt", "old"})
      files = %{"T-001" => {"value.txt", "new"}, "T-002" => {"b.txt", "b"}}

      script!(files, fn ctx ->
        if ctx.role == "builder" and ctx.step == :first,
          do: park(test, {ctx.code, hit(counter, {ctx.code, :first})})
      end)

      enqueue(oban, a)
      enqueue(oban, b)

      # Both worktrees were born from the old main, and both builders are parked.
      parked = collect_parked([{"T-001", 1}, {"T-002", 1}])

      # A goes all the way: verified, integrated and done while B still has not built a thing.
      release(parked[{"T-001", 1}])
      await_done([a], "T-A done")
      assert File.read!(Path.join(root, "value.txt")) == "new"
      assert_history_green(root, base)
      after_a = git!(root, ["rev-parse", "HEAD"])

      # B builds on the old base, is verified on top of the new main and fails there.
      release(parked[{"T-002", 1}])
      assert_receive {:parked, {"T-002", 2}, second_run}, 60_000

      # B went back to its builder; the main holds only A and is green.
      assert status(b) == :in_progress
      assert git!(root, ["rev-parse", "HEAD"]) == after_a
      assert commit_subjects(root) == ["T-001: write value.txt", "initial"]
      refute File.exists?(Path.join(root, "b.txt"))
      assert {:ok, %{code: 0}} = Command.run(root, "node", ["check.js"])
      assert_history_green(root, base)

      assert :ok = AgentSupervisor.stop_agent(b.id)
      await(fn -> not Process.alive?(second_run) end, "B's agent dead")
    end
  end

  describe "killing one agent" do
    test "does not take the others down, loses no work and the dead one finishes after a requeue",
         %{root: root, base: base, project: project, oban: oban, counter: counter} do
      test = self()
      tasks = for letter <- ~w(a b c), do: letter_task!(project, code(letter), letter)
      [_, _, victim] = tasks
      files = Map.new(~w(a b c), &{code(&1), {"#{&1}.txt", &1}})

      script!(files, fn ctx ->
        cond do
          # The victim writes its file (first turn) and is parked on the SECOND turn.
          ctx.code == "T-003" and ctx.role == "builder" and ctx.step == :after_tool and
              hit(counter, {ctx.code, :after_tool}) == 1 ->
            park(test, :victim)

          # When the victim comes back, report what its tree holds before it does anything.
          ctx.code == "T-003" and ctx.role == "builder" and ctx.step == :first and
              hit(counter, {ctx.code, :first}) == 2 ->
            send(test, {:again, File.read(Path.join(ctx.root, "c.txt"))})

          true ->
            :ok
        end
      end)

      Enum.each(tasks, &enqueue(oban, &1))

      %{victim: victim_pid} = collect_parked([:victim])
      tree = Worktree.path(project.id, "T-003", base: base)
      assert File.read!(Path.join(tree, "c.txt")) == "c"

      # The other two finish while the victim is parked...
      await_done(Enum.take(tasks, 2), "the other two done")

      # ...and killing the victim does not touch anything that is done.
      assert :ok = AgentSupervisor.stop_agent(victim.id)
      await(fn -> not Process.alive?(victim_pid) end, "victim dead")
      await(fn -> status(victim) == :in_progress and no_agent?(victim) end, "victim off")
      assert Enum.all?(Enum.take(tasks, 2), &(status(&1) == :done))

      # What it had written is still in ITS tree (not committed, not lost).
      assert File.read!(Path.join(tree, "c.txt")) == "c"

      # Back to the queue, as a restart would: the builder starts again on the same tree.
      await(fn -> job_over?(victim) end, "the dead job is over")
      enqueue(oban, victim)
      assert_receive {:again, {:ok, "c"}}, 60_000
      await_done([victim], "victim done")

      assert Enum.sort(commit_subjects(root)) ==
               Enum.sort([
                 "initial",
                 "T-001: write a.txt",
                 "T-002: write b.txt",
                 "T-003: write c.txt"
               ])

      assert_history_green(root, base)
      await(fn -> match?({:ok, [_]}, Worktree.list(root)) end, "worktrees swept")
      assert_nothing_left(root)
    end
  end

  describe "a dependent task" do
    test "stays in the backlog until its dependency is done and is born with its code",
         %{root: root, base: base, project: project, oban: oban} do
      test = self()
      first = letter_task!(project, "T-001", "a")
      dependent = letter_task!(project, "T-004", "d", status: :backlog, after: [first])
      files = %{"T-001" => {"a.txt", "a"}, "T-004" => {"d.txt", "d"}}

      script!(files, fn ctx ->
        cond do
          ctx.code == "T-001" and ctx.role == "builder" and ctx.step == :first ->
            park(test, :first)

          ctx.code == "T-004" and ctx.role == "builder" and ctx.step == :first ->
            send(test, {:dependent_tree, File.read(Path.join(ctx.root, "a.txt"))})

          true ->
            :ok
        end
      end)

      enqueue(oban, first)
      %{first: pid} = collect_parked([:first])
      assert status(dependent) == :backlog

      release(pid)
      await_done([first], "T-a done")
      # The promotion is the worker's; the dispatch of the ready task is the round's.
      await(fn -> status(dependent) == :ready end, "dependent ready")
      assert git!(root, ["log", "--pretty=%s"]) =~ "T-001: write a.txt"
      enqueue(oban, dependent)

      assert_receive {:dependent_tree, {:ok, "a"}}, 60_000
      await_done([dependent], "T-d done")

      assert_history_green(root, base)
      await(fn -> match?({:ok, [_]}, Worktree.list(root)) end, "worktrees swept")
      assert_nothing_left(root)
    end
  end

  defp no_agent?(task), do: Enum.all?(AgentSupervisor.list(), &(&1.task_id != task.id))

  defp job_over?(task) do
    Repo.all(
      from(j in Oban.Job,
        where: fragment("?->>'task_id' = ?", j.args, ^to_string(task.id)),
        where: j.state in ["available", "executing", "scheduled", "retryable"]
      )
    ) == []
  end
end
