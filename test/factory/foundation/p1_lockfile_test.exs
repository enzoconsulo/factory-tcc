defmodule Factory.Foundation.P1LockfileTest do
  @moduledoc """
  P1 of the foundation proof — a foundation with no lockfile. The scripted builder writes the
  manifest and asks for the installer through its `run` tool: the request runs through
  `Factory.Queue.ManagedInstall` (the mark of a managed install is there while it runs, with the
  installer's limit), the lockfile enters the task's commit and the task goes on to the verifier.

  The variant, for an ecosystem whose manifest the factory can read (`lock_check` in
  `Factory.Ecosystems`, Node today): the session ends with a manifest that declares dependencies
  and no lockfile, and the cycle is `commit_refused` with the command to run; no verifier is
  dispatched. An ecosystem with no `lock_check` is never refused (what the factory cannot read
  it does not refuse), so its cell proves the main road only, and says so in its title.

  One test per ecosystem whose sheet (`Factory.Foundation`) lists `:p1`: the main road and the
  variant are one cell. The installer is the agent's double (`opts[:run_runner]`): no network.
  """

  # async: false: the configured provider and the sandboxed connection are global.
  use Factory.QueueWorkerCase, async: false

  import Factory.FoundationCase

  alias Factory.Ecosystems
  alias Factory.Foundation
  alias Factory.Queue.Worker
  alias Factory.Tasks.Task, as: TaskSchema

  @moduletag :foundation
  @moduletag :capture_log
  @moduletag timeout: 240_000

  setup do
    test_provider!()
  end

  # The `{manifest, installer}` the commit checks for the ecosystem `id`, or `nil`.
  defp lock_check(id), do: Enum.find(Ecosystems.catalog(), &(&1.id == id))[:lock_check]

  # The variant: a builder that writes the manifest and does NOT install.
  defp no_lockfile!(sheet, base, {manifest, installer}) do
    {_manifest, manifest_text} = sheet.manifest
    root = repo!(Path.join(base, "no-lock"), %{"README.md" => "a new project
"})
    task = wt_task!(project_at!(root), %{status: :ready, code: "T-002"}, manifest, "git status")

    script!(
      builder_script([
        write_block("1", manifest, manifest_text),
        report("wrote the manifest")
      ])
    )

    assert :ok = Worker.execute(task.id, :builder, wt_opts(base))

    assert [cycle] = cycles_of(task)
    assert cycle.outcome == "commit_refused", "a manifest with no lockfile was committed"

    assert cycle.report =~
             "commit refused: #{manifest} declares dependencies and there is no lockfile: " <>
               ~s(run "#{installer}")

    assert Repo.get!(TaskSchema, task.id).status == :in_progress
    refute_enqueued(worker: Worker, args: %{task_id: task.id, role: "verifier"})
  end

  for sheet <- Foundation.applicable(:p1) do
    @tag foundation: {:p1, sheet.id}
    @tag ecosystem: sheet.id
    test "#{cell(sheet, :p1)} the installer the builder asks for runs managed and its lockfile " <>
           "is committed" <>
           if(Enum.find(Ecosystems.catalog(), &(&1.id == sheet.id))[:lock_check],
             do: "; with no lockfile the commit is refused with the command to run",
             else: " (no lock_check: a manifest with no lockfile is not refused)"
           ) do
      sheet = Foundation.sheet!(unquote(sheet.id))
      {manifest, manifest_text} = sheet.manifest
      {lockfile, _content} = sheet.lockfile
      base = base!("p1")

      root =
        repo!(Path.join(base, "repo"), %{
          ".gitignore" => sheet.deps_dir <> "/\n",
          "README.md" => "a new project\n"
        })

      project = project_at!(root)
      task = wt_task!(project, %{status: :ready, code: "T-001"}, manifest, "git status")

      script!(
        builder_script([
          write_block("1", manifest, manifest_text),
          run_block("2", sheet.installer),
          report("wrote the manifest and installed")
        ])
      )

      opts = wt_opts(base, run_runner: run_double(sheet, self()))
      assert :ok = Worker.execute(task.id, :builder, opts)

      installer = sheet.installer
      limit = Ecosystems.installer_timeout()

      assert_received {:installed, ^installer, timeout, true},
                      "the agent's installer did not run through the managed install"

      # What is left of the request's limit: the lock and the git calls before it spent a little.
      assert timeout <= limit and timeout > limit * 0.9

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert tracked?(root, "task/T-001", manifest)
      assert tracked?(root, "task/T-001", lockfile), "the lockfile is not in the task's commit"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "verifier"})

      if check = lock_check(sheet.id), do: no_lockfile!(sheet, base, check)

      record!(:p1, sheet.id, Foundation.degree(sheet, :p1))
    end
  end
end
