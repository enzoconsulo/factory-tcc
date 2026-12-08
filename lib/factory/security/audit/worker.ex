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

  alias Factory.Conception
  alias Factory.Conception.Phases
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
      audit(project, phase, [])
    else
      nil -> {:cancel, :project_or_phase_gone}
    end
  end

  @doc false
  # `perform/1` with the options of `Audit.run/3` (tests pass the fake provider's `:needle`).
  @spec audit(Project.t(), Phase.t(), keyword()) :: :ok | {:error, term()}
  def audit(project, phase, opts) do
    case Audit.run(project, phase, opts) do
      {:ok, result} ->
        Logger.info(
          "security audit: phase #{phase.version} of #{project.name}: " <>
            "#{length(result.survivors)} surviving finding(s), report at #{result.path}"
        )

        commit_last_phase_report(project, phase, result.path)
        :ok

      {:error, :already_audited} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Nothing serialises this commit with a builder integrating into the project's tree, so only
  # the report of the LAST phase of the roadmap is committed here: nothing runs after it to carry
  # it (FAB-707.9). A phase before it leaves its report for the next task's commit
  # (`Queue.Worker.Commit`). "Last" is the roadmap's fact (`Phases.last_phase?/2`), not the
  # largest `position` in the database: the plan of each phase inserts its own row, so the phase
  # being audited is the only (largest) one there until its milestone plans the next.
  defp commit_last_phase_report(project, phase, path) do
    if is_binary(path) and File.exists?(path) and Phases.last_phase?(project, phase.version) do
      relative = path |> Path.relative_to(project.path) |> String.replace("\\", "/")

      Conception.commit_files(
        project,
        [relative],
        "chore(security): audit, phase #{phase.version}"
      )
    end
  end
end
