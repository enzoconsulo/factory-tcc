defmodule Mix.Tasks.Factory.RoadmapTaskTest do
  @moduledoc "FAB-407.26: `--retry` hands a phase at the milestone failure limit back to the factory."

  use Factory.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Factory.Conception
  alias Factory.Conception.Phases
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Task
  alias Mix.Tasks.Factory.Roadmap

  setup do
    root = Path.join(System.tmp_dir!(), "roadmap-task-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "roadmap-task-#{System.unique_integer([:positive])}",
        path: root,
        conception_state: "awaiting_approval"
      })
      |> Repo.insert!()

    dir = Conception.directory(project)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "roadmap.json"), Jason.encode!(%{"phases" => [phase("P1")]}))
    {:ok, project} = Conception.approve(project)

    {:ok, needle} = Fake.start(script: [plan_answer()])
    {:ok, _} = Phases.plan_phase(project, "P1", needle: needle)
    Repo.update_all(from(t in Task, where: t.project_id == ^project.id), set: [status: :done])

    Mix.shell(Mix.Shell.Process)
    on_exit(fn -> Mix.shell(Mix.Shell.IO) end)
    %{project: project, state_file: Path.join(dir, "roadmap-state.json")}
  end

  defp phase(id) do
    %{
      "id" => id,
      "title" => "phase #{id}",
      "objective" => "what is true after #{id}",
      "deliverables" => ["thing #{id}"],
      "milestone" => %{"criterion" => "#{id} works", "command" => "mix test test/x_test.exs"},
      "planned_tasks" => Enum.map(1..8, &"task #{id}.#{&1}"),
      "depends_on" => []
    }
  end

  defp plan_answer do
    tasks =
      for id <- 1..8 do
        %{
          "id" => id,
          "title" => "P1 task #{id}",
          "goal" => "part #{id}",
          "context" => "c",
          "areas" =>
            ["lib/p1_#{id}.ex", "test/x_#{id}_test.exs"] ++
              if(id == 1, do: ["_management/ci.json"], else: []),
          "criteria" => [%{"text" => "ok", "command" => "mix test test/x_#{id}_test.exs"}],
          "dependencies" => []
        }
      end

    phases = [
      %{
        "version" => "P1",
        "title" => "phase P1",
        "milestones" => [%{"title" => "m", "task" => 1}]
      }
    ]

    text = "```json\n#{Jason.encode!(%{"tasks" => tasks, "phases" => phases})}\n```"
    Fake.response(blocks: [%{type: :text, text: text}])
  end

  # The phase as two failed milestones leave it (the counting itself is locked in phases_test).
  defp failures!(project, file, count) do
    state = put_in(Phases.state(project), ["phases", "P1", "milestone_failures"], count)
    File.write!(file, Jason.encode!(state))
  end

  test "--retry at the limit prints {:ok, 1}", %{project: project, state_file: file} do
    failures!(project, file, 2)
    Roadmap.run(["--project", project.name, "--retry", "P1"])
    assert_received {:mix_shell, :info, ["{:ok, 1}"]}
  end

  test "--retry below the limit is refused", %{project: project, state_file: file} do
    failures!(project, file, 1)

    assert_raise Mix.Error, ~r/refused: :not_at_limit/, fn ->
      Roadmap.run(["--project", project.name, "--retry", "P1"])
    end
  end
end
