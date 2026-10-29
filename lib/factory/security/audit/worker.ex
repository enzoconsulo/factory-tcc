defmodule Factory.Security.Audit.Worker do
  @moduledoc """
  The Oban job of `Factory.Security.Audit`: audits ONE phase of ONE project.

  Unique per `{project_id, phase_id}` across every job state with `period: :infinity`, so a
  phase is enqueued once for good. It runs on its own 1-wide `:security` queue, so it never
  competes with the builder, verifier and reviewer queues. A phase that already has a report
  completes without calling the provider.
  """

  use Oban.Worker, queue: :security, max_attempts: 3

  require Logger

  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Security.Audit

  @doc "The job changeset for the audit of `phase`."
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
      case Audit.run(project, phase) do
        {:ok, result} ->
          Logger.info(
            "security audit: phase #{phase.version} of #{project.name}: " <>
              "#{length(result.survivors)} surviving finding(s), report at #{result.path}"
          )

          :ok

        {:error, :already_audited} ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    else
      nil -> {:cancel, :project_or_phase_gone}
    end
  end
end
