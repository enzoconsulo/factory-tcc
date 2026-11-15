defmodule Factory.Foundation.P1LockfileTest do
  @moduledoc """
  P1 of the foundation proof — a foundation with no lockfile. The scripted builder writes the
  manifest and asks for the installer through its `run` tool: the request runs through
  `Factory.Queue.ManagedInstall` (the mark of a managed install is there while it runs, with the
  installer's limit), the lockfile enters the task's commit and the task goes on to the verifier.

  One test per ecosystem whose sheet (`Factory.Foundation`) lists `:p1`. The installer is the
  agent's double (`opts[:run_runner]`): no network.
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

  for sheet <- Foundation.applicable(:p1) do
    @tag foundation: {:p1, sheet.id}
    @tag ecosystem: sheet.id
    test "#{cell(sheet, :p1)} the installer the builder asks for runs managed and its lockfile " <>
           "is committed" do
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
      timeout = Ecosystems.installer_timeout()

      assert_received {:installed, ^installer, ^timeout, true},
                      "the agent's installer did not run through the managed install"

      assert Repo.get!(TaskSchema, task.id).status == :in_testing
      assert tracked?(root, "task/T-001", manifest)
      assert tracked?(root, "task/T-001", lockfile), "the lockfile is not in the task's commit"
      assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "verifier"})

      record!(:p1, sheet.id, Foundation.degree(sheet, :p1))
    end
  end
end
