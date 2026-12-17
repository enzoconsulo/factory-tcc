defmodule Factory.Conception.Phases.Worker do
  @moduledoc """
  The Oban jobs of `Factory.Conception.Phases`, on their own 1-wide `:planning` queue. Three
  kinds, each unique forever except for a `discarded` or `cancelled` job (a job that died or
  was refused must be enqueueable again):

    * `plan_job/2` - `{project_id, plan}`: plans a roadmap phase;
    * `close_job/2` - `{project_id, phase_id, attempt}`: closes a finished phase (like the audit
      job); `attempt` is the number of failed milestones, so each closing after a failure is a
      new job;
    * `reassess_job/2` - `{project_id, reassess}`: the critic rewrites the remaining phases.

  A milestone that could not be decided is tried again later (`snooze`), up to
  `@max_undecided` runs. A quota wall met by any of the three (the planner and the critic call
  the provider) records the wall in `Factory.Quota` and snoozes until the quota reopens, up to
  `@max_quota_waits` runs, instead of burning the three attempts in a minute.

  Both ceilings count the runs by `meta["snoozed"]`, where Oban counts them: a snooze gives the
  attempt back (`inc: [attempt: -1]`), so `attempt` never grows while a job snoozes.
  """

  use Oban.Worker, queue: :planning, max_attempts: 3

  require Logger

  alias Factory.Conception.Phases
  alias Factory.Planner
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Quota
  alias Factory.Repo

  @doc "Job that plans the roadmap phase `id`."
  @spec plan_job(integer(), String.t()) :: Ecto.Changeset.t()
  def plan_job(project_id, id), do: new(%{project_id: project_id, plan: id}, unique(:plan))

  @doc "Job that closes `phase` (unique per `{project_id, phase_id, attempt}`)."
  @spec close_job(Phase.t(), non_neg_integer()) :: Ecto.Changeset.t()
  def close_job(%Phase{id: phase_id, project_id: project_id}, attempt \\ 0),
    do:
      new(
        %{project_id: project_id, phase_id: phase_id, attempt: attempt},
        unique([:phase_id, :attempt])
      )

  @doc "Job that reassesses the roadmap after trouble in phase `id`."
  @spec reassess_job(integer(), String.t()) :: Ecto.Changeset.t()
  def reassess_job(project_id, id),
    do: new(%{project_id: project_id, reassess: id}, unique(:reassess))

  @unique_states [:available, :scheduled, :executing, :retryable, :completed]

  defp unique(keys) do
    [
      unique: [
        fields: [:args, :worker],
        keys: [:project_id | List.wrap(keys)],
        states: @unique_states,
        period: :infinity
      ]
    ]
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => project_id} = args} = job) do
    case Repo.get(Project, project_id) do
      nil -> {:cancel, :project_gone}
      project -> project |> run(args) |> settle(job)
    end
  end

  @max_undecided 6
  @undecided_wait 600
  @max_quota_waits 12
  @quota_floor 60

  defp settle({:ok, :milestone_inconclusive}, job) do
    if runs(job) >= @max_undecided,
      do: {:cancel, :milestone_inconclusive},
      else: {:snooze, @undecided_wait}
  end

  defp settle({:quota, reason, reopens_at}, job) do
    if runs(job) >= @max_quota_waits do
      {:error, reason}
    else
      report_quota(reopens_at)
      {:snooze, quota_wait(reopens_at)}
    end
  end

  defp settle(result, _job), do: result

  # This run plus the snoozes behind it (Oban keeps `attempt` still while a job snoozes).
  defp runs(%Oban.Job{meta: meta}), do: (Map.get(meta || %{}, "snoozed") || 0) + 1

  # Seconds until the quota reopens plus the clock-skew margin; the floor when the time is
  # unknown or already past.
  defp quota_wait(reopens_at) do
    case Quota.reopen_time(reopens_at) do
      %DateTime{} = at ->
        ms = DateTime.diff(at, DateTime.utc_now(), :millisecond)
        if ms > 0, do: div(ms + Quota.margin() + 999, 1000), else: @quota_floor

      nil ->
        @quota_floor
    end
  end

  # The same signal `Factory.Agents.Loop` reports: pauses the queues and wakes the autopilot.
  # Best effort: without a quota server the wall stays only in the log.
  defp report_quota(reopens_at) do
    Quota.hit({:quota, reopens_at})
  catch
    :exit, reason ->
      Logger.warning(
        "phase planning hit the quota with no quota server to record it: #{inspect(reason)}"
      )

      :ok
  end

  defp run(project, %{"plan" => id}), do: result(Phases.plan_phase(project, id))

  defp run(project, %{"phase_id" => phase_id}) do
    case Repo.get(Phase, phase_id) do
      nil -> {:cancel, :phase_gone}
      phase -> result(Phases.close_phase(project, phase))
    end
  end

  defp run(project, %{"reassess" => id}),
    do: result(Phases.reassess(project, id, "replans or failed milestones"))

  defp result({:error, :already_planned}), do: :ok
  # Cancelled, not completed: once the human confirms the scope, the phase is queued again.
  defp result({:error, :scope_review_pending}), do: {:cancel, :scope_review_pending}
  defp result({:error, {:dependency_not_done, _id}}), do: :ok
  # A plan the validation refused (after its one chance to be fixed) is refused again by a cold
  # rerun: cancel instead of letting Oban run the planner from scratch two more times. A
  # transient failure (provider, database) stays an `:error` and is retried. A quota wall waits
  # for the quota (`settle/2`). A valid plan the database refuses by changeset is refused again
  # by a rerun, so it is cancelled too; a database error that is not a changeset is retried.
  defp result({:error, {:provider, {:quota, reopens_at}}} = error),
    do: {:quota, elem(error, 1), reopens_at}

  defp result({:error, {:write_failed, _step, %Ecto.Changeset{}} = reason}),
    do: {:cancel, reason}

  defp result({:error, reason}) do
    if Planner.refusal?(reason), do: {:cancel, reason}, else: {:error, reason}
  end

  defp result({:ok, :milestone_inconclusive} = undecided), do: undecided
  defp result(_ok), do: :ok
end
