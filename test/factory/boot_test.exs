defmodule Factory.BootTest do
  @moduledoc """
  `Factory.Boot`: after a restart the factory comes back by itself. Orphaned jobs return to the
  queue, every transient task gets its job, the autopilots that were enabled start again, and in
  `:worktree` the worktrees of stopped tasks are swept.
  """

  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  alias Factory.Autopilot.Server
  alias Factory.Boot
  alias Factory.Projects.Project
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tools.Command

  setup do
    project = project!("boot")

    dir = Path.join(System.tmp_dir!(), "boot-test-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(dir) end)

    %{project: project, dir: dir}
  end

  defp project!(prefix, path \\ "C:/tmp/boot") do
    %Project{}
    |> Project.changeset(%{name: "#{prefix}-#{System.unique_integer([:positive])}", path: path})
    |> Repo.insert!()
  end

  defp task!(project, status) do
    Repo.insert!(%TaskSchema{
      project_id: project.id,
      code: "T-#{System.unique_integer([:positive])}",
      title: "t",
      status: status
    })
  end

  defp pilot_file!(dir, project_id, enabled?) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "#{project_id}.json"), Jason.encode!(%{"enabled?" => enabled?}))
  end

  defp stop_pilot_on_exit(project_id) do
    on_exit(fn ->
      case GenServer.whereis(Server.name(project_id)) do
        nil -> :ok
        pid -> DynamicSupervisor.terminate_child(Factory.Autopilot.Supervisor, pid)
      end
    end)
  end

  test "the config switch off (what the suite uses) makes the boot do nothing", %{project: p} do
    assert Application.get_env(:factory, :boot_recovery) == false
    task = task!(p, :in_progress)

    assert Boot.run() == :disabled
    assert [] = all_enqueued(worker: Worker, args: %{task_id: task.id})
  end

  test "a job left executing by a dead node goes back to available; one from this boot stays",
       %{project: p} do
    old = task!(p, :in_progress)
    fresh = task!(p, :in_testing)
    {:ok, old_job} = Oban.insert(Worker.new_job(old.id, :builder))
    {:ok, fresh_job} = Oban.insert(Worker.new_job(fresh.id, :verifier))
    boot_time = DateTime.utc_now()

    set_executing(old_job, DateTime.add(boot_time, -60, :second))
    set_executing(fresh_job, DateTime.add(boot_time, 60, :second))

    summary = Boot.run(enabled: true, before: boot_time, autopilot_dir: "no-such-dir")

    assert summary.released == 1
    assert Repo.get!(Oban.Job, old_job.id).state == "available"
    assert Repo.get!(Oban.Job, fresh_job.id).state == "executing"
  end

  test "a transient task without a job gets one at boot", %{project: p} do
    task = task!(p, :in_review)

    summary = Boot.run(enabled: true, autopilot_dir: "no-such-dir")

    assert task.id in summary.enqueued
    assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "reviewer"})
  end

  test "an autopilot persisted as enabled is started; a disabled one is not", %{
    project: p,
    dir: dir
  } do
    off = project!("boot-off", "C:/x")

    pilot_file!(dir, p.id, true)
    pilot_file!(dir, off.id, false)
    stop_pilot_on_exit(p.id)
    stop_pilot_on_exit(off.id)

    summary = Boot.run(enabled: true, autopilot_dir: dir)

    assert summary.pilots == [p.id]
    assert is_pid(GenServer.whereis(Server.name(p.id)))
    assert GenServer.whereis(Server.name(off.id)) == nil
  end

  describe "isolation: :worktree" do
    test "the worktree of a done task planted before the boot is gone after it", %{dir: dir} do
      base = Path.join(System.tmp_dir!(), "boot-wt-#{System.unique_integer([:positive])}")
      root = Path.join(base, "repo")
      wt = Path.join(base, "wt")
      File.mkdir_p!(root)
      File.mkdir_p!(wt)
      on_exit(fn -> File.rm_rf(base) end)

      git!(root, ["init", "-b", "main"])
      git!(root, ["config", "user.email", "factory@test.local"])
      git!(root, ["config", "user.name", "Factory Test"])
      File.write!(Path.join(root, "README.md"), "hello\n")
      git!(root, ["add", "-A"])
      git!(root, ["commit", "-m", "initial"])

      project = project!("boot-wt", root)
      task = task!(project, :in_progress)

      sweep = [
        isolation: :worktree,
        worktree_base: wt,
        free_mb: fn _ -> {:ok, 100_000} end,
        gate_attempts: 2,
        gate_sleep_ms: 5,
        discard: :sync
      ]

      {:ok, %{root: tree}} =
        Workspace.for_task(%{code: task.code, project: project}, :builder, sweep)

      assert File.dir?(tree)
      Repo.update!(Ecto.Changeset.change(task, status: :done))

      Boot.run(enabled: true, autopilot_dir: dir, sweep: sweep)

      refute File.dir?(tree)
      assert {:ok, [_main_only]} = Worktree.list(root)
    end
  end

  defp set_executing(job, attempted_at) do
    Oban.Job
    |> Ecto.Query.where([j], j.id == ^job.id)
    |> Repo.update_all(
      set: [
        state: "executing",
        attempted_at: attempted_at,
        attempted_by: ["dead@node", "q"],
        attempt: 1
      ]
    )
  end

  defp git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end
end
