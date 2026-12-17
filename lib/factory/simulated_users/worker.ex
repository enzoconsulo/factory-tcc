defmodule Factory.SimulatedUsers.Worker do
  @moduledoc """
  The Oban job of `Factory.SimulatedUsers`: the simulated users of ONE approved phase of ONE
  project, enqueued by the phase closing (`Factory.SimulatedUsers.maybe_enqueue/3`).

  Same shape as `Factory.Security.Audit.Worker`: unique per `{project_id, phase_id}` across every
  job state with `period: :infinity`, on its own 1-wide `:simulated_users` queue. `max_attempts:
  1`: a paid run is never repeated by itself (each costs an estimated US$ 4-10).
  """

  use Oban.Worker, queue: :simulated_users, max_attempts: 1

  require Logger

  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.SimulatedUsers

  @doc "The job changeset for the simulated users of `phase`."
  @spec new_job(Phase.t()) :: Ecto.Changeset.t()
  def new_job(%Phase{id: phase_id, project_id: project_id}) do
    new(%{project_id: project_id, phase_id: phase_id},
      unique: [
        fields: [:args, :worker],
        keys: [:project_id, :phase_id],
        states: Oban.Job.unique_states(:all),
        period: :infinity
      ]
    )
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"project_id" => project_id, "phase_id" => phase_id}}) do
    with %Project{} = project <- Repo.get(Project, project_id),
         %Phase{} = phase <- Repo.get(Phase, phase_id) do
      {:ok, result} = SimulatedUsers.run(project, phase)

      Logger.info(
        "simulated users: phase #{phase.version} of #{project.name}: #{result.status}, " <>
          "#{length(result.tasks)} corrective task(s), report at #{result.path}"
      )

      :ok
    else
      nil -> {:cancel, :project_or_phase_gone}
    end
  end
end
