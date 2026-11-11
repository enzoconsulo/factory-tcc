defmodule Factory.Conception.Phases.Worker do
  @moduledoc """
  The Oban jobs of `Factory.Conception.Phases`, on their own 1-wide `:planning` queue. Three
  kinds, each unique across every state with `period: :infinity` (enqueued once for good):

    * `plan_job/2` - `{project_id, plan}`: plans a roadmap phase (the first, after approval);
    * `close_job/1` - `{project_id, phase_id}`: closes a finished phase (like the audit job);
    * `reassess_job/2` - `{project_id, reassess}`: the critic rewrites the remaining phases.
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

  @doc "Job that closes `phase` (unique per `{project_id, phase_id}`)."
  @spec close_job(Phase.t()) :: Ecto.Changeset.t()
  def close_job(%Phase{id: phase_id, project_id: project_id}),
    do: new(%{project_id: project_id, phase_id: phase_id}, unique(:phase_id))

  @doc "Job that reassesses the roadmap after trouble in phase `id`."
  @spec reassess_job(integer(), String.t()) :: Ecto.Changeset.t()
  def reassess_job(project_id, id),
    do: new(%{project_id: project_id, reassess: id}, unique(:reassess))

  defp unique(key) do
    [
      unique: [
        fields: [:args, :worker],
        keys: [:project_id, key],
        states: Oban.Job.unique_states(:all),
        period: :infinity
      ]
    ]
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => project_id} = args}) do
    case Repo.get(Project, project_id) do
      nil -> {:cancel, :project_gone}
      project -> run(project, args)
    end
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

  defp result({:error, reason}) when reason in [:already_planned, :scope_review_pending], do: :ok
  defp result({:error, {:dependency_not_done, _id}}), do: :ok
  # A plan the validation refused (after its one chance to be fixed) is refused again by a cold
  # rerun: cancel instead of letting Oban run the planner from scratch two more times. A
  # transient failure (provider, quota, database) stays an `:error` and is retried.
  defp result({:error, reason}) do
    if Planner.refusal?(reason), do: {:cancel, reason}, else: {:error, reason}
  end

  defp result(_ok), do: :ok
end
