defmodule Factory.Queue.SweepReportTest do
  @moduledoc """
  `Factory.Queue.Workspace.sweep/2` reports itself (FAB-503.5): how long it held the project gate
  and how many worktrees it visited and removed, as the event `[:factory, :worktree, :sweep]`
  and one `info` line.
  """

  use Factory.DataCase, async: false

  import ExUnit.CaptureLog

  alias Factory.Projects.Project
  alias Factory.Queue.Workspace
  alias Factory.Tasks.Area
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tools.Command

  setup do
    base = Path.join(System.tmp_dir!(), "sweep-report-#{System.unique_integer([:positive])}")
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

    project =
      %Project{}
      |> Project.changeset(%{name: "report-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    opts = [
      isolation: :worktree,
      worktree_base: wt,
      free_mb: fn _ -> {:ok, 100_000} end,
      gate_attempts: 2,
      gate_sleep_ms: 5,
      discard: :sync
    ]

    %{project: project, opts: opts}
  end

  defp git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end

  test "9. three live worktrees and one stopped: the event says 4 trees, 1 removed", ctx do
    %{project: project, opts: opts} = ctx
    for code <- ["T-1", "T-2", "T-3"], do: tree!(project, code, opts)
    stopped = tree!(project, "T-4", opts)
    Repo.update!(Ecto.Changeset.change(stopped, status: :done))

    me = self()
    handler = "sweep-report-#{System.unique_integer([:positive])}"
    id = project.id

    :telemetry.attach(
      handler,
      [:factory, :worktree, :sweep],
      fn _name, measurements, meta, _config ->
        if meta[:project_id] == id, do: send(me, {:sweep, measurements})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    # The test config logs from `:warning` up; this module is not async, so nothing else runs.
    previous = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous) end)

    log =
      capture_log([level: :info], fn ->
        assert [%{code: "T-4"}] = Workspace.sweep(project, opts)
      end)

    assert_received {:sweep, %{trees: 4, removed: 1, duration_ms: ms}}
    assert is_integer(ms) and ms >= 0

    assert log =~
             ~r/workspace: sweep of project #{id}: 4 trees, 1 removed, \d+ ms under the gate/
  end

  defp tree!(project, code, opts) do
    task =
      Repo.insert!(%TaskSchema{
        project_id: project.id,
        code: code,
        title: "t",
        status: :in_progress
      })

    %Area{} |> Area.changeset(%{task_id: task.id, path: "lib/a.ex"}) |> Repo.insert!()
    {:ok, _} = Workspace.for_task(%{code: code, project: project}, :builder, opts)
    task
  end
end
