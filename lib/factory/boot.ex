defmodule Factory.Boot do
  @moduledoc """
  Runs once after the supervision tree is up, so that after a restart the factory comes back
  by itself (FAB-505.1). A node is the only runner, so on boot no job of a previous run is
  alive. In order:

    1. jobs left `executing` by the previous run go back to `available`
       (`Factory.Queue.Rescue.release_executing/2`). Only those attempted BEFORE the boot started:
       Oban may already have picked up an `available` job in this boot, and that one is alive;
    2. every task in a transient state gets its job back (`Factory.Queue.Worker.ensure_jobs/2`);
    3. the autopilot of every project whose persisted file says `"enabled?": true` is started
       (`Factory.Autopilot.ensure_started/2`);
    4. in `isolation: :worktree` only, the worktrees of tasks that stopped are swept
       (`Factory.Queue.Workspace.sweep/2`). In `:shared` nothing is called.

  `Factory.Recovery.reconcile/1` is NOT called here, on purpose. It sends `in_testing` and
  `in_review` tasks back to `in_progress` and spends an attempt. With the job returned to the
  queue the verifier or the reviewer simply runs again, at no cost to the attempts. It remains
  the manual tool behind the Resume button.

  A failure in any step is logged as a warning and the next step runs: the boot never takes the
  application down. `config :factory, :boot_recovery, false` (the test config) turns it off.
  """

  use Task, restart: :temporary

  import Ecto.Query, only: [from: 2]

  alias Factory.Autopilot.Server
  alias Factory.Projects.Project
  alias Factory.Queue.Rescue
  alias Factory.Queue.Worker
  alias Factory.Queue.Workspace
  alias Factory.Repo
  alias Factory.Tasks.Task, as: TaskSchema

  require Logger

  @transient [:in_progress, :in_testing, :in_review]
  @stopped [:done, :blocked, :cancelled]
  # A worktree of a task that stopped longer ago than this was swept long since.
  @recent_days 7

  @type summary :: %{
          released: non_neg_integer(),
          enqueued: [integer()],
          pilots: [term()],
          swept: [term()]
        }

  @doc false
  def start_link(opts), do: Task.start_link(fn -> _ = run(opts) end)

  @doc """
  The boot, synchronously. Options: `:enabled` (default `config :factory, :boot_recovery`,
  itself `true`), `:before` (the boot time, default now), `:oban`, `:autopilot_dir`, and
  `:sweep` (options of `Workspace.sweep/2`). Returns `:disabled` or a summary.
  """
  @spec run(keyword()) :: :disabled | summary()
  def run(opts \\ []) do
    enabled = Keyword.get_lazy(opts, :enabled, fn -> enabled?() end)

    if enabled do
      summary = do_run(opts)

      Logger.info(
        "boot: #{summary.released} orphaned job(s) released, " <>
          "#{length(summary.enqueued)} task(s) got a job, " <>
          "autopilots restarted: #{inspect(summary.pilots)}, " <>
          "projects swept: #{inspect(summary.swept)}"
      )

      summary
    else
      :disabled
    end
  end

  defp enabled?, do: Application.get_env(:factory, :boot_recovery, true)

  defp do_run(opts) do
    oban = Keyword.get(opts, :oban, Oban)
    before = Keyword.get_lazy(opts, :before, &DateTime.utc_now/0)

    %{
      released: guarded(:release, 0, fn -> Rescue.release_executing(oban, before) end),
      enqueued:
        guarded(:ensure_jobs, [], fn ->
          :all |> Worker.ensure_jobs(oban: oban) |> Enum.map(& &1.id)
        end),
      pilots: guarded(:autopilots, [], fn -> start_pilots(opts) end),
      swept: guarded(:sweep, [], fn -> sweep(Keyword.get(opts, :sweep, [])) end)
    }
  end

  defp guarded(step, default, fun) do
    fun.()
  rescue
    exception ->
      Logger.warning("boot: step #{step} failed: #{Exception.message(exception)}")
      default
  catch
    kind, reason ->
      Logger.warning("boot: step #{step} failed: #{inspect({kind, reason})}")
      default
  end

  defp start_pilots(opts) do
    dir = Keyword.get_lazy(opts, :autopilot_dir, &Server.directory/0)

    # `File.ls`, not `Path.wildcard`: a Windows path with backslashes is read as escapes there.
    dir
    |> File.ls()
    |> then(fn
      {:ok, names} -> names
      _missing -> []
    end)
    |> Enum.filter(&String.ends_with?(&1, ".json"))
    |> Enum.map(&Path.join(dir, &1))
    |> Enum.flat_map(&enabled_project/1)
    |> Enum.filter(&Repo.exists?(from(p in Project, where: p.id == ^&1)))
    |> Enum.sort()
    |> Enum.filter(fn project_id ->
      guarded({:autopilot, project_id}, false, fn ->
        _ = Factory.Autopilot.ensure_started(project_id, dir: dir)
        true
      end)
    end)
  end

  defp enabled_project(file) do
    with {id, ".json"} <- Integer.parse(Path.basename(file)),
         {:ok, content} <- File.read(file),
         {:ok, %{"enabled?" => true}} <- Jason.decode(content) do
      [id]
    else
      _ -> []
    end
  end

  defp sweep(sweep_opts) do
    if Workspace.isolation(sweep_opts) == :worktree do
      Enum.filter(projects_to_sweep(), &sweep_project(&1, sweep_opts))
    else
      []
    end
  end

  defp projects_to_sweep do
    since = DateTime.add(DateTime.utc_now(), -@recent_days * 86_400, :second)

    from(t in TaskSchema,
      where: t.status in ^@transient or (t.status in ^@stopped and t.updated_at >= ^since),
      distinct: true,
      select: t.project_id,
      order_by: t.project_id
    )
    |> Repo.all()
  end

  defp sweep_project(project_id, sweep_opts) do
    case Repo.get(Project, project_id) do
      nil ->
        false

      project ->
        _ = Workspace.sweep(project, sweep_opts)
        true
    end
  end
end
