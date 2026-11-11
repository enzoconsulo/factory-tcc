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
  `@max_undecided` runs.
  """

  use Oban.Worker, queue: :planning, max_attempts: 3

  alias Factory.Conception.Phases
  alias Factory.Planner
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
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

  defp settle({:ok, :milestone_inconclusive}, %Oban.Job{attempt: attempt}) do
    if attempt >= @max_undecided,
      do: {:cancel, :milestone_inconclusive},
      else: {:snooze, @undecided_wait}
  end

  defp settle(result, _job), do: result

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
  # transient failure (provider, quota, database) stays an `:error` and is retried.
  defp result({:error, reason}) do
    if Planner.refusal?(reason), do: {:cancel, reason}, else: {:error, reason}
  end

  defp result({:ok, :milestone_inconclusive} = undecided), do: undecided
  defp result(_ok), do: :ok
end
