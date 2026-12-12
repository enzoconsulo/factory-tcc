defmodule Mix.Tasks.Factory.Conceive do
  @shortdoc "Conceives a whole project before its task plan (and approves the result)"

  @moduledoc """
  Runs the conception flow of `Factory.Conception` for a new project.

      mix factory.conceive "<request>" --project <name>
      mix factory.conceive "<request>" --project <name> --domain <domain>
      mix factory.conceive "<request>" --project <name> --pictures photos|drawings
      mix factory.conceive --approve --project <name> [--tile N]

  The first form runs briefing, research, concept, critic and roadmap validation, writing each
  output under `<project>/_management/conception/` and one row per step in the database. If it
  is interrupted (quota, provider error), running it again resumes at the first step that is not
  done. It ends with the project `awaiting_approval`: nothing is planned until
  `--approve` releases it (`Factory.Conception.approve/1`, also callable by the panel).

  Running against the real `claude` CLI consumes subscription quota. Tests use
  `Factory.Provider.Fake`.
  """

  use Mix.Task

  alias Factory.Conception

  @impl Mix.Task
  def run(args) do
    Factory.Quiet.start!()

    {opts, rest} =
      OptionParser.parse!(args,
        strict: [
          project: :string,
          domain: :string,
          pictures: :string,
          approve: :boolean,
          tile: :integer
        ]
      )

    name = Keyword.get(opts, :project) || usage!()

    if Keyword.get(opts, :approve, false) do
      approve(name, opts[:tile])
    else
      conceive(List.first(rest) || usage!(), name, opts)
    end
  end

  @spec usage!() :: no_return()
  defp usage!,
    do:
      Mix.raise(
        "usage: mix factory.conceive \"<request>\" --project <name> | " <>
          "mix factory.conceive --approve --project <name>"
      )

  defp approve(name, tile) do
    case Conception.approve(name, tile: tile) do
      {:ok, project} ->
        Mix.shell().info(
          "project #{project.name}: conception approved (tile #{project.conception_tile}), " <>
            "the plan may start"
        )

        case Conception.chosen(project) do
          %{refined: true} -> Mix.shell().info("  refined into DESIGN.md")
          %{error: error} when is_binary(error) -> Mix.shell().info("  not refined: #{error}")
          _none -> :ok
        end

      {:error, reason} ->
        Mix.raise("approval refused: #{inspect(reason)}")
    end
  end

  defp conceive(request, name, opts) do
    case Conception.run(request, name, domain: opts[:domain], pictures: opts[:pictures]) do
      {:ok, %{project: project, steps: steps}} ->
        Enum.each(steps, fn step ->
          Mix.shell().info("  #{step.key} #{step.name}: #{step.status} (#{step.cost_usd} USD)")
        end)

        Mix.shell().info(
          "project #{project.name}: #{project.conception_state}; review " <>
            "#{Conception.directory(project)} and run: " <>
            "mix factory.conceive --approve --project #{project.name}"
        )

      {:error, reason} ->
        Mix.raise(stop_message(reason))
    end
  end

  @doc false
  # Guard errors are not interruptions: running again cannot resume them.
  def stop_message(reason) when reason == :already_approved,
    do: "conception stopped: #{inspect(reason)}"

  def stop_message({:project_already_exists, _} = reason),
    do: "conception stopped: #{inspect(reason)}"

  def stop_message(reason), do: "conception stopped: #{inspect(reason)} (run again to resume)"
end
