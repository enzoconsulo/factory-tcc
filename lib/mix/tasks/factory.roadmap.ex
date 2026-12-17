defmodule Mix.Tasks.Factory.Roadmap do
  @shortdoc "Plans or closes a phase of a conceived project's roadmap"

  @moduledoc """
  The manual door of `Factory.Conception.Phases` (FAB-407.5). The automatic path is the Oban
  `:planning` queue (approval -> phase 1; a closed phase with an approved milestone -> the next);
  this task does the same by hand, with the same guards (a phase is planned once).

      mix factory.roadmap --project <name> --plan P1
      mix factory.roadmap --project <name> --close P1
      mix factory.roadmap --project <name> --retry P1
      mix factory.roadmap --project <name> --status
      mix factory.roadmap --project <name> --confirm-scope

  `--plan` and `--close` call the provider selected by `FACTORY_PROVIDER` (a real model spends
  quota; the model per phase comes from `config :factory, :phase_planner`).

  `--close` runs the milestone now; `--retry` hands a phase at the milestone failure limit back
  to the factory for one more round (FAB-407.26): its milestone is queued and, if it fails, the
  correctives are born. Quiet, the job stays `available` until the application starts.
  """

  use Mix.Task

  alias Factory.Conception.Phases
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Repo

  @impl Mix.Task
  def run(args) do
    Factory.Quiet.start!()

    {opts, _rest} =
      OptionParser.parse!(args,
        strict: [
          project: :string,
          plan: :string,
          close: :string,
          retry: :string,
          status: :boolean,
          confirm_scope: :boolean
        ]
      )

    project = project!(opts[:project])

    cond do
      id = opts[:plan] -> report(Phases.plan_phase(project, id))
      id = opts[:close] -> close(project, id)
      id = opts[:retry] -> report(Phases.retry_phase(project, id))
      opts[:confirm_scope] -> report(Phases.confirm_scope(project))
      true -> Mix.shell().info(Jason.encode!(Phases.state(project), pretty: true))
    end
  end

  defp close(project, id) do
    case Repo.get_by(Phase, project_id: project.id, version: id) do
      nil -> Mix.raise("no phase #{id} in the database of #{project.name}")
      phase -> report(Phases.close_phase(project, phase))
    end
  end

  defp project!(nil), do: Mix.raise("usage: mix factory.roadmap --project <name> [...]")

  defp project!(name) do
    Repo.get_by(Project, name: name) || Mix.raise("project #{name} not found")
  end

  defp report({:error, reason}), do: Mix.raise("refused: #{inspect(reason)}")
  defp report(other), do: Mix.shell().info(inspect(other, limit: 5, printable_limit: 200))
end
