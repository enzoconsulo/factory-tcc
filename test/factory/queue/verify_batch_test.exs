defmodule Factory.Queue.VerifyBatchTest do
  @moduledoc """
  The verifier of a task in `:worktree` verifies and integrates a LOT: every other task of the
  project that waits in `in_testing` with only machine-checkable criteria rides along. The lot is
  chained on the integration bench, proven by ONE battery on top and fast-forwarded in one go; a
  red top is split in halves, and no verdict ever comes out of a mixed top.

  Everything real except the model: git repositories, `node` as the suite and the criteria. The
  suite counts its own runs in a file outside the repository, so "one battery" is a number.

  async: false: it is the same global setup as the other worktree tests.
  """

  use Factory.DataCase, async: false

  @moduletag :capture_log
  @moduletag timeout: 120_000

  alias Ecto.Adapters.SQL
  alias Factory.Projects.Project
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.RawFile
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tools.Command

  @expect """
  const fs = require('fs');
  const [, , file, wanted] = process.argv;
  const found = fs.existsSync(file) ? fs.readFileSync(file, 'utf8') : '(missing)';
  if (found !== wanted) { console.error(file + ' is ' + found + ', wanted ' + wanted); process.exit(1); }
  """

  @ci """
  {"stages": [{"name": "tests", "command": "node check.js"}]}
  """

  defp suite(counter) do
    """
    const fs = require('fs');
    fs.appendFileSync(#{Jason.encode!(counter)}, 'run\\n');
    const bad = [];
    for (const name of fs.readdirSync('.')) {
      const letter = /^([a-z])\\.txt$/.exec(name);
      if (letter && fs.readFileSync(name, 'utf8') !== letter[1]) bad.push(name);
    }
    if (fs.existsSync('value.txt') && fs.readFileSync('value.txt', 'utf8') === 'new' && fs.existsSync('b.txt'))
      bad.push('b.txt together with the new value.txt');
    if (bad.length) { console.error('suite red: ' + bad.join(', ')); process.exit(1); }
    """
  end

  defp unique, do: System.unique_integer([:positive])

  defp git(root, args), do: Command.run(root, "git", args)

  defp git!(root, args) do
    {:ok, %{code: 0, stdout: out}} = git(root, args)
    String.trim(out)
  end

  # The checkout may turn line endings (autocrlf): compare words, not bytes.
  defp lines(path), do: path |> File.read!() |> String.split()

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    RawFile.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content, [:raw])
  end

  setup do
    base = Path.join(System.tmp_dir!(), "vb-wt-#{unique()}")
    root = Path.join(System.tmp_dir!(), "vb-root-#{unique()}")
    counter = Path.join(System.tmp_dir!(), "vb-counter-#{unique()}.txt")
    RawFile.mkdir_p!(base)
    RawFile.mkdir_p!(root)
    File.write!(counter, "")

    # Raw (FAB-503.5): two git trees with their worktrees per test, never queued on file_server_2.
    on_exit(fn ->
      RawFile.rm_rf(base)
      RawFile.rm_rf(root)
      File.rm(counter)
    end)

    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "factory@test.local"])
    git!(root, ["config", "user.name", "Factory Test"])
    write(root, "check.js", suite(counter))
    write(root, "tools/expect.js", @expect)
    write(root, "_management/ci.json", @ci)
    write(root, "value.txt", "old")
    write(root, "shared.txt", "base")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "initial"])

    project =
      %Project{}
      |> Project.changeset(%{name: "batch-#{unique()}", path: root})
      |> Repo.insert!()

    opts = [
      isolation: :worktree,
      worktree_base: base,
      free_mb: fn _ -> {:ok, 100_000} end,
      gate_attempts: 1,
      gate_sleep_ms: 1,
      discard: :sync,
      verify_batch: 8
    ]

    %{root: root, base: base, project: project, opts: opts, counter: counter}
  end

  defp batteries(counter),
    do: counter |> File.read!() |> String.split("\n", trim: true) |> length()

  # A task in `in_testing` whose proof is `node tools/expect.js <proof_file> <proof_content>`,
  # built (committed) in its own worktree: `file` holds `content`.
  defp built_task!(ctx, code, file, content, proof \\ nil) do
    {proof_file, proof_content} = proof || {file, content}

    task =
      %TaskSchema{}
      |> TaskSchema.changeset(%{
        project_id: ctx.project.id,
        code: code,
        title: "write #{file}",
        status: :in_testing
      })
      |> Repo.insert!()

    Repo.insert!(%Area{task_id: task.id, path: file})

    Repo.insert!(%Criterion{
      task_id: task.id,
      text: "#{proof_file} holds #{proof_content}",
      command: "node tools/expect.js #{proof_file} #{proof_content}",
      level: :executed
    })

    build!(ctx, task, file, content)
    task
  end

  # Like `built_task!/5`, with several files in the one commit and the `area` the task declares;
  # the proof is the first file that is not a lockfile.
  defp built_with!(ctx, code, area, files) do
    task =
      %TaskSchema{}
      |> TaskSchema.changeset(%{
        project_id: ctx.project.id,
        code: code,
        title: "write #{area}",
        status: :in_testing
      })
      |> Repo.insert!()

    Repo.insert!(%Area{task_id: task.id, path: area})

    {file, content} =
      files |> Enum.reject(&String.ends_with?(elem(&1, 0), "lock.json")) |> Enum.min()

    Repo.insert!(%Criterion{
      task_id: task.id,
      text: "#{file} holds #{content}",
      command: "node tools/expect.js #{file} #{content}",
      level: :executed
    })

    {:ok, %{root: tree}} =
      Workspace.for_task(%{task | project: ctx.project}, :builder, ctx.opts)

    Enum.each(files, fn {path, text} -> write(tree, path, text) end)
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "#{code}: #{task.title}"])
    task
  end

  defp build!(ctx, task, file, content) do
    {:ok, %{root: tree}} =
      Workspace.for_task(%{task | project: ctx.project}, :builder, ctx.opts)

    write(tree, file, content)
    git!(tree, ["add", "-A"])
    git!(tree, ["commit", "-m", "#{task.code}: #{task.title}"])
    tree
  end

  defp letters!(ctx) do
    for {letter, n} <- Enum.with_index(~w(a b c), 1),
        do: built_task!(ctx, "T-60#{n}", "#{letter}.txt", letter)
  end

  defp status(task), do: Repo.get!(TaskSchema, task.id).status
  defp subjects(root), do: git!(root, ["log", "--pretty=%s"]) |> String.split(~r/\r?\n/)
  defp cycles(task), do: Repo.all(from(c in Cycle, where: c.task_id == ^task.id))

  defp ancestor?(root, code),
    do:
      match?(
        {:ok, %{code: 0}},
        git(root, ["merge-base", "--is-ancestor", "task/" <> code, "HEAD"])
      )

  describe "a lot of mechanical tasks" do
    test "three tasks, ONE run of the suite, a linear main and each branch behind it",
         %{root: root, opts: opts, counter: counter} = ctx do
      [a, b, c] = tasks = letters!(ctx)

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert batteries(counter) == 1
      assert Enum.map(tasks, &status/1) == [:in_review, :in_review, :in_review]

      assert subjects(root) == [
               "T-603: write c.txt",
               "T-602: write b.txt",
               "T-601: write a.txt",
               "initial"
             ]

      assert git!(root, ["rev-list", "--merges", "HEAD"]) == ""
      assert Enum.all?(~w(T-601 T-602 T-603), &ancestor?(root, &1))

      for task <- tasks do
        assert [cycle] = cycles(task)
        assert cycle.outcome == "approved"
        assert cycle.report =~ "Integrated into main"
        assert cycle.report =~ "(batch of 3)"
      end

      models =
        Repo.all(
          from(d in Dispatch,
            join: cy in Cycle,
            on: cy.id == d.cycle_id,
            where: cy.task_id in ^Enum.map([a, b, c], & &1.id),
            select: d.model
          )
        )

      assert models == ["none", "none", "none"]
    end

    test "one of them fails its own criterion: the others are integrated, it is rejected with ITS output",
         %{root: root, opts: opts, counter: counter} = ctx do
      a = built_task!(ctx, "T-601", "a.txt", "a")
      b = built_task!(ctx, "T-602", "b.txt", "b", {"b.txt", "wrong"})
      c = built_task!(ctx, "T-603", "c.txt", "c")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b), status(c)] == [:in_review, :in_progress, :in_review]
      assert subjects(root) == ["T-603: write c.txt", "T-601: write a.txt", "initial"]
      assert [cycle] = cycles(b)
      assert cycle.outcome != "approved"
      assert cycle.report =~ "b.txt is b, wanted wrong"
      assert batteries(counter) <= 5
    end

    test "green alone and red together: the first is integrated, the second rejected with the suite's output",
         %{root: root, opts: opts} = ctx do
      a = built_task!(ctx, "T-601", "value.txt", "new")
      b = built_task!(ctx, "T-602", "b.txt", "b")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b)] == [:in_review, :in_progress]
      assert subjects(root) == ["T-601: write value.txt", "initial"]
      refute File.exists?(Path.join(root, "b.txt"))
      assert [cycle] = cycles(b)
      assert cycle.report =~ "suite red: b.txt together with the new value.txt"
    end

    test "the job of a task that already left in_testing ends ok, with no transition and no event",
         %{opts: opts} = ctx do
      task = built_task!(ctx, "T-601", "a.txt", "a")
      Repo.update_all(from(t in TaskSchema, where: t.id == ^task.id), set: [status: :in_review])

      id = "vb-events-#{unique()}"
      test = self()

      :telemetry.attach_many(
        id,
        [
          [:factory, :dispatch, :start],
          [:factory, :dispatch, :stop],
          [:factory, :task, :transition]
        ],
        fn name, _m, meta, _c -> send(test, {:event, name, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert status(task) == :in_review
      assert cycles(task) == []
      refute_received {:event, _, _}
    end

    test "a task with a criterion that has no command is not part of the lot",
         %{root: root, opts: opts, counter: counter} = ctx do
      a = built_task!(ctx, "T-601", "a.txt", "a")
      c = built_task!(ctx, "T-602", "c.txt", "c")
      Repo.insert!(%Criterion{task_id: c.id, text: "reads well", command: nil, level: :judged})

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(c)] == [:in_review, :in_testing]
      assert subjects(root) == ["T-601: write a.txt", "initial"]
      assert batteries(counter) == 1
    end

    test "a fall after the fast-forward and before the transitions: the next job approves without a new battery",
         %{root: root, opts: opts, counter: counter} = ctx do
      [a, b, c] = tasks = letters!(ctx)
      tips = for code <- ~w(T-601 T-602 T-603), do: git!(root, ["rev-parse", "task/" <> code])

      assert :ok = Worker.execute(a.id, :verifier, [{:after_ff, fn -> :crash end} | opts])

      # The main already holds the three; nothing was moved or transitioned.
      assert Enum.map(tasks, &status/1) == [:in_testing, :in_testing, :in_testing]
      assert length(subjects(root)) == 4

      assert for(code <- ~w(T-601 T-602 T-603), do: git!(root, ["rev-parse", "task/" <> code])) ==
               tips

      assert batteries(counter) == 1

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert Enum.map([a, b, c], &status/1) == [:in_review, :in_review, :in_review]
      assert batteries(counter) == 1
      assert length(subjects(root)) == 4
      assert Enum.all?(~w(T-601 T-602 T-603), &ancestor?(root, &1))
    end

    # R-W10: the project was built in `:shared` (the commit went straight to the main, no branch,
    # no record of the gate) and its verifier now runs in `:worktree`.
    defp built_in_shared!(ctx, code, content) do
      task =
        %TaskSchema{}
        |> TaskSchema.changeset(%{
          project_id: ctx.project.id,
          code: code,
          title: "write a.txt",
          status: :in_testing
        })
        |> Repo.insert!()

      Repo.insert!(%Area{task_id: task.id, path: "a.txt"})

      Repo.insert!(%Criterion{
        task_id: task.id,
        text: "a.txt holds a",
        command: "node tools/expect.js a.txt a",
        level: :executed
      })

      write(ctx.root, "a.txt", content)
      git!(ctx.root, ["add", "-A"])
      git!(ctx.root, ["commit", "-m", "#{code}: #{task.title}"])
      task
    end

    test "work that reached the main in the shared tree is approved WITH a battery, not as already integrated",
         %{opts: opts, counter: counter} = ctx do
      task = built_in_shared!(ctx, "T-611", "a")

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert status(task) == :in_review
      assert batteries(counter) == 1
      assert [cycle] = cycles(task)
      refute cycle.report =~ "already on the main"
    end

    test "work that reached the main in the shared tree and fails its criterion is rejected",
         %{opts: opts} = ctx do
      task = built_in_shared!(ctx, "T-612", "x")

      assert :ok = Worker.execute(task.id, :verifier, opts)

      assert status(task) == :in_progress
    end

    # R-N2: the lot closes through the same `settle/7`; a trigger refuses the verifier's cycle
    # row, so recording the verdict of the first member raises inside the lot.
    @tag :capture_log
    test "an exception while the lot's verdicts are recorded counts on the lead: two walls, the third blocks it",
         %{opts: opts} = ctx do
      [a, b, c] = letters!(ctx)
      on_exit(fn -> :persistent_term.erase({Worker, :exception_walls, a.id, :verifier}) end)

      SQL.query!(Repo, """
      CREATE FUNCTION rn2_refuse_cycle() RETURNS trigger AS $$
      BEGIN
        RAISE EXCEPTION 'the cycle row was refused';
      END;
      $$ LANGUAGE plpgsql
      """)

      SQL.query!(Repo, """
      CREATE TRIGGER rn2_refuse_cycle BEFORE INSERT ON cycles
      FOR EACH ROW WHEN (NEW.role = 'verifier') EXECUTE FUNCTION rn2_refuse_cycle()
      """)

      for _wall <- 1..2 do
        assert {:wall, 60} = Worker.execute(a.id, :verifier, opts)
        assert Enum.map([a, b, c], &status/1) == [:in_testing, :in_testing, :in_testing]
        assert cycles(a) == []
      end

      # R-F5: the third wall blocks the lead and the job has nothing left to repeat (`:ok`); the
      # motive is written on the lead's blocking cycle.
      assert :ok = Worker.execute(a.id, :verifier, opts)
      assert [status(a), status(b), status(c)] == [:blocked, :in_testing, :in_testing]
      assert [%{role: "ladder", outcome: "blocked", report: motive}] = cycles(a)
      assert motive =~ "the verifier raised: "
    end

    test "a task that conflicts with the main itself is rejected with the files; the others are integrated",
         %{root: root, opts: opts} = ctx do
      b = built_task!(ctx, "T-602", "shared.txt", "from-b")
      write(root, "shared.txt", "moved")
      git!(root, ["commit", "-am", "main moves"])
      a = built_task!(ctx, "T-601", "a.txt", "a")
      c = built_task!(ctx, "T-603", "c.txt", "c")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b), status(c)] == [:in_review, :in_progress, :in_review]
      assert [cycle] = cycles(b)
      assert cycle.report =~ "conflict with the main in: shared.txt"
    end

    test "two tasks carrying the same lockfile: ONE battery, both integrated, the first lockfile stays",
         %{root: root, opts: opts, counter: counter} = ctx do
      write(root, "app/package-lock.json", "one\ntwo\nthree\n")
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "lockfile"])

      a =
        built_with!(ctx, "T-601", "app", %{
          "app/package-lock.json" => "one\nfrom-a\nthree\n",
          "app/a.txt" => "a"
        })

      b =
        built_with!(ctx, "T-602", "app/package.json", %{
          "app/package-lock.json" => "one\nfrom-b\nthree\n",
          "app/b.txt" => "b"
        })

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b)] == [:in_review, :in_review]
      assert batteries(counter) == 1
      assert git!(root, ["rev-list", "--merges", "HEAD"]) == ""
      assert Enum.all?(~w(T-601 T-602), &ancestor?(root, &1))
      assert lines(Path.join(root, "app/package-lock.json")) == ["one", "from-a", "three"]
      assert File.read!(Path.join(root, "app/b.txt")) == "b"
      assert Enum.all?([a, b], &(Repo.get!(TaskSchema, &1.id).attempts == 0))
    end

    test "the neighbour that conflicts with it fails: it leaves the lot unjudged, then integrates",
         %{root: root, opts: opts} = ctx do
      a = built_task!(ctx, "T-601", "shared.txt", "from-a", {"shared.txt", "wrong"})
      b = built_task!(ctx, "T-602", "shared.txt", "from-b")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b)] == [:in_progress, :in_testing]
      assert [cycle] = cycles(a)
      assert cycle.report =~ "shared.txt is from-a, wanted wrong"
      assert cycles(b) == []
      assert Repo.get!(TaskSchema, b.id).attempts == 0
      assert subjects(root) == ["initial"]

      assert :ok = Worker.execute(b.id, :verifier, opts)

      assert status(b) == :in_review
      assert subjects(root) == ["T-602: write shared.txt", "initial"]
    end

    test "the neighbour that conflicts with it is green: it stays in testing, then conflicts with the main",
         %{root: root, opts: opts} = ctx do
      a = built_task!(ctx, "T-601", "shared.txt", "from-a")
      b = built_task!(ctx, "T-602", "shared.txt", "from-b")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b)] == [:in_review, :in_testing]
      assert cycles(b) == []
      assert subjects(root) == ["T-601: write shared.txt", "initial"]

      assert :ok = Worker.execute(b.id, :verifier, opts)

      assert status(b) == :in_progress
      assert [cycle] = cycles(b)
      assert cycle.report =~ "conflict with the main in: shared.txt"
    end
  end

  # FAB-404.12: a screen task meets the interface gate inside a lot too. The detector is a double
  # that records every call and reports `script-error` (a blocking rule) on the files in `bad`.
  describe "the interface gate inside a lot" do
    setup %{base: base} do
      before = Application.get_env(:factory, :interface_gate)

      on_exit(fn ->
        case before do
          nil -> Application.delete_env(:factory, :interface_gate)
          value -> Application.put_env(:factory, :interface_gate, value)
        end
      end)

      %{calls: Path.join(base, "detector-calls.txt")}
    end

    defp gate!(ctx, bad) do
      script = Path.join(ctx.base, "fake-detector.js")

      File.write!(script, """
      const fs = require('fs');
      fs.appendFileSync(#{Jason.encode!(ctx.calls)}, process.argv.slice(2).join(' ') + '\\n');
      const bad = #{Jason.encode!(bad)};
      const found = process.argv.slice(4).filter((t) => bad.includes(t)).map((t) => ({
        antipattern: 'script-error', name: 'Uncaught script error on load', severity: 'error',
        file: t, line: 3, snippet: 'ReferenceError: cart is not defined'
      }));
      process.stdout.write(JSON.stringify(found));
      process.exitCode = found.length ? 2 : 0;
      """)

      configure_gate!(enabled: true, detector: {"node", [script]})
    end

    defp configure_gate!(changes) do
      config = Application.get_env(:factory, :interface_gate, [])
      Application.put_env(:factory, :interface_gate, Keyword.merge(config, changes))
    end

    defp detector_calls(calls) do
      if File.exists?(calls),
        do: calls |> File.read!() |> String.split("\n", trim: true) |> length(),
        else: 0
    end

    test "a blocking finding in A's screen: A leaves the lot and is rejected with the gate, B is integrated",
         %{root: root, opts: opts} = ctx do
      gate!(ctx, ["a.html"])
      a = built_task!(ctx, "T-621", "a.html", "a")
      b = built_task!(ctx, "T-622", "b.html", "b")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b)] == [:in_progress, :in_review]
      assert [cycle] = cycles(a)
      assert cycle.outcome != "approved"
      assert cycle.report =~ "interface gate"
      assert cycle.report =~ "script-error"
      assert cycle.report =~ "a.html:3"
      refute ancestor?(root, "T-621")
      assert subjects(root) == ["T-622: write b.html", "initial"]
      assert [b_cycle] = cycles(b)
      assert b_cycle.outcome == "approved"
    end

    test "no blocking finding: ONE battery, both integrated, each cycle carries the gate",
         %{root: root, opts: opts, counter: counter} = ctx do
      gate!(ctx, [])
      a = built_task!(ctx, "T-623", "a.html", "a")
      b = built_task!(ctx, "T-624", "b.html", "b")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b)] == [:in_review, :in_review]
      assert batteries(counter) == 1
      assert Enum.all?(~w(T-623 T-624), &ancestor?(root, &1))

      for task <- [a, b] do
        assert [cycle] = cycles(task)
        assert cycle.outcome == "approved"
        assert cycle.report =~ "(batch of 2)"
        assert cycle.report =~ "the screens pass the interface gate"
      end
    end

    test "an unavailable detector: both integrated, the note in each cycle, no rejection",
         %{root: root, opts: opts, counter: counter} = ctx do
      configure_gate!(enabled: true, detector: {"no-such-npx-#{unique()}", []})
      a = built_task!(ctx, "T-625", "a.html", "a")
      b = built_task!(ctx, "T-626", "b.html", "b")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b)] == [:in_review, :in_review]
      assert batteries(counter) == 1
      assert Enum.all?(~w(T-625 T-626), &ancestor?(root, &1))

      for task <- [a, b] do
        assert [cycle] = cycles(task)
        assert cycle.outcome == "approved"
        assert cycle.report =~ "Interface gate: unavailable"
      end
    end

    test "a lot with no screen area never calls the detector",
         %{root: root, opts: opts, counter: counter, calls: calls} = ctx do
      gate!(ctx, ["a.txt", "b.txt"])
      a = built_task!(ctx, "T-627", "a.txt", "a")
      b = built_task!(ctx, "T-628", "b.txt", "b")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert detector_calls(calls) == 0
      assert [status(a), status(b)] == [:in_review, :in_review]
      assert batteries(counter) == 1
      assert subjects(root) == ["T-628: write b.txt", "T-627: write a.txt", "initial"]

      for task <- [a, b] do
        assert [cycle] = cycles(task)
        refute cycle.report =~ "interface gate"
      end
    end
  end

  describe "the integration bench" do
    test "is not a task worktree and goes away with the last non-terminal task",
         %{root: root, project: project, opts: opts, base: base} = ctx do
      [a | _] = tasks = letters!(ctx)
      assert :ok = Worker.execute(a.id, :verifier, opts)

      bench = Worktree.path(project.id, "_integration", base: base)
      assert File.dir?(bench)
      codes = Enum.map(Workspace.live(project), & &1.code)
      assert "_integration" not in codes
      assert Enum.sort(codes) == ["T-601", "T-602", "T-603"]

      Repo.update_all(
        from(t in TaskSchema, where: t.id in ^Enum.map(tasks, & &1.id)),
        set: [status: :done]
      )

      Workspace.sweep(project, opts)

      refute File.exists?(bench)
      assert {:ok, [_main]} = Worktree.list(root)
    end
  end

  # FAB-503.5 (rev-lote, P5+): the bench follows the fingerprint of the lockfiles of the TOP, after
  # the chain and before the lot's battery. The installer is a double that records where it ran.
  describe "the dependencies of the integration bench" do
    test "a lot that adds a dependency installs again on the bench and closes with ONE battery; the next lot does not",
         %{root: root, project: project, base: base, counter: counter} = ctx do
      write(root, "package.json", ~s({"name": "x"}\n))
      write(root, "package-lock.json", ~s({"lockfileVersion": 3}\n))
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "node project"])

      {:ok, log} = Agent.start_link(fn -> [] end)

      runner = fn tree, program, _args ->
        Agent.update(log, &[{Path.expand(tree), program} | &1])
        {:ok, %{code: 0, stdout: ""}}
      end

      opts = Keyword.put(ctx.opts, :setup_runner, runner)
      ctx = %{ctx | opts: opts}
      bench = Path.expand(Worktree.path(project.id, "_integration", base: base))
      on_bench = fn -> Agent.get(log, &Enum.count(&1, fn {tree, _} -> tree == bench end)) end

      a =
        built_with!(ctx, "T-611", "package.json", %{
          "package.json" => ~s({"name": "x", "dependencies": {"left-pad": "1"}}\n),
          "package-lock.json" => ~s({"lockfileVersion": 3, "packages": {"left-pad": {}}}\n),
          "a.txt" => "a"
        })

      b = built_task!(ctx, "T-612", "b.txt", "b")

      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert [status(a), status(b)] == [:in_review, :in_review]
      assert batteries(counter) == 1
      assert on_bench.() == 2, "installed on creation and again for the lockfile of the top"

      c = built_task!(ctx, "T-613", "c.txt", "c")
      d = built_task!(ctx, "T-614", "d.txt", "d")

      assert :ok = Worker.execute(c.id, :verifier, opts)

      assert [status(c), status(d)] == [:in_review, :in_review]
      assert batteries(counter) == 2
      assert on_bench.() == 2, "same lockfile on the top: no install"
      assert Agent.get(log, &Enum.all?(&1, fn {_tree, program} -> program == "npm" end))
    end
  end

  describe "an integration bench that cannot be prepared" do
    defp low_disk(opts),
      do: Keyword.merge(opts, free_mb: fn _ -> {:ok, 10} end, min_free_mb: 1024)

    defp pair!(ctx, n) do
      for {letter, k} <- Enum.with_index(~w(a b)) do
        built_task!(ctx, "T-#{n}#{k}", "#{letter}#{n}.txt", letter)
      end
    end

    test "low disk: no wall, no block, no attempt; the group is verified one by one",
         %{opts: opts, counter: counter} = ctx do
      [a, _b] = tasks = pair!(ctx, 70)

      assert :ok = Worker.execute(a.id, :verifier, low_disk(opts))

      assert Enum.map(tasks, &status/1) == [:in_review, :in_review]
      assert batteries(counter) == 2

      for task <- tasks do
        assert Repo.get!(TaskSchema, task.id).attempts == 0
        refute Enum.any?(cycles(task), &((&1.report || "") =~ "integration"))
      end
    end

    test "a bench that git cannot touch is set aside and rebuilt by the next lot",
         %{root: root, project: project, opts: opts, base: base, counter: counter} = ctx do
      [first | _] = pair!(ctx, 71)
      assert :ok = Worker.execute(first.id, :verifier, opts)
      assert batteries(counter) == 1

      bench = Worktree.path(project.id, "_integration", base: base)
      assert File.dir?(bench)

      {:ok, %{stdout: dir}} = git(bench, ["rev-parse", "--git-dir"])
      lock = bench |> then(&Path.expand(String.trim(dir), &1)) |> Path.join("index.lock")
      File.write!(lock, "")

      [a, _b] = tasks = pair!(ctx, 72)
      assert :ok = Worker.execute(a.id, :verifier, opts)

      assert Enum.map(tasks, &status/1) == [:in_review, :in_review]
      assert batteries(counter) == 3
      {:ok, entries} = Worktree.list(root)
      refute Enum.any?(entries, &(Path.expand(&1.path) == Path.expand(bench)))

      [c, _d] = pair!(ctx, 73)
      assert :ok = Worker.execute(c.id, :verifier, opts)
      assert batteries(counter) == 4
      assert File.dir?(bench)
    end

    # Last resort, measured (R-CI3): each run is ~80 git spawns (two builder worktrees of ~17
    # and the group verified one by one, ~46), ~15 s on Windows; the six runs are the claim (one
    # more than the five git walls the integration tolerates before blocking), and every spawn is
    # `lib/`'s. 77-93 s isolated against the module's 120 s, 120-124 s with another suite beside
    # it (overran, and lost the sandbox connection at its 120 s ownership): 300 s, which
    # `DataCase` also gives the connection, keeps the isolated run under a third of the ceiling.
    @tag timeout: 300_000
    test "six runs in a row never block anybody", %{opts: opts} = ctx do
      for n <- 80..85 do
        [a, _b] = tasks = pair!(ctx, n)
        assert :ok = Worker.execute(a.id, :verifier, low_disk(opts))
        assert Enum.map(tasks, &status/1) == [:in_review, :in_review]
      end

      refute Repo.exists?(from(t in TaskSchema, where: t.status == :blocked))
    end
  end
end
