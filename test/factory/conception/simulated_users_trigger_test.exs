defmodule Factory.Conception.SimulatedUsersTriggerTest do
  @moduledoc """
  FAB-705.4 (R-E4c): closing a phase whose milestone PASSED enqueues the simulated users run
  (`Factory.SimulatedUsers.Worker`) and goes on; a failed milestone enqueues nothing. The
  simulation is never a gate: the closing result is the same with it on or off.

  `async: false`: the Oban instance is global and the test changes the application env.
  """

  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  import Ecto.Query, only: [from: 2]

  alias Factory.Conception
  alias Factory.Conception.Phases
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.SimulatedUsers
  alias Factory.SimulatedUsers.Worker
  alias Factory.Tasks.Task

  setup do
    previous = Application.get_env(:factory, :simulated_users)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:factory, :simulated_users, previous),
        else: Application.delete_env(:factory, :simulated_users)
    end)

    Application.put_env(:factory, :simulated_users, %{enabled: true, at: [:first, :last]})

    root = Path.join(System.tmp_dir!(), "simtrigger-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "simtrigger-#{System.unique_integer([:positive])}",
        path: root,
        conception_state: "awaiting_approval"
      })
      |> Repo.insert!()

    dir = Conception.directory(project)
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "roadmap.json"),
      Jason.encode!(%{"phases" => [entry("P1", []), entry("P2", ["P1"])]})
    )

    simulated = Path.join([root, "_management", "simulated_users"])
    File.mkdir_p!(simulated)
    File.write!(Path.join(simulated, "tasks.json"), Jason.encode!([%{"id" => "T1"}]))

    {:ok, approved} = Conception.approve(project)
    {:ok, _} = Phases.plan_phase(approved, "P1", needle: script([plan_answer("P1")]))

    from(t in Task, where: t.project_id == ^approved.id) |> Repo.update_all(set: [status: :done])
    %{project: approved, phase: Repo.get_by!(Phase, project_id: approved.id, version: "P1")}
  end

  defp entry(id, depends_on) do
    %{
      "id" => id,
      "title" => "phase #{id}",
      "objective" => "what is true after #{id}",
      "deliverables" => ["thing #{id}"],
      "milestone" => %{"criterion" => "#{id} works", "command" => "mix test test/x_test.exs"},
      "planned_tasks" => Enum.map(1..8, &"task #{id}.#{&1}"),
      "depends_on" => depends_on
    }
  end

  defp plan_answer(version) do
    tasks =
      for id <- 1..8 do
        %{
          "id" => id,
          "title" => "#{version} task #{id}",
          "goal" => "part #{id}",
          "context" => "c",
          "areas" =>
            ["lib/#{String.downcase(version)}_#{id}.ex", "test/x_#{id}_test.exs"] ++
              if(id == 1, do: ["_management/ci.json"], else: []),
          "criteria" => [%{"text" => "ok", "command" => "mix test test/x_#{id}_test.exs"}],
          "dependencies" => [],
          "reads" => []
        }
      end

    phases = [
      %{
        "version" => version,
        "title" => "phase #{version}",
        "milestones" => [%{"title" => "m", "task" => 1}]
      }
    ]

    text = "```json\n#{Jason.encode!(%{"tasks" => tasks, "phases" => phases})}\n```"
    Fake.response(blocks: [%{type: :text, text: text}])
  end

  defp script(list) do
    {:ok, needle} = Fake.start(script: list)
    needle
  end

  test "an approved milestone enqueues the simulated users and still plans the next phase",
       %{project: project, phase: phase} do
    needle = script([plan_answer("P2")])

    assert {:ok, :planned, %{phase: "P2"}} =
             Phases.close_phase(project, phase, needle: needle, milestone: fn _, _ -> :passed end)

    assert_enqueued(worker: Worker, args: %{project_id: project.id, phase_id: phase.id})
  end

  test "a failed milestone enqueues nothing", %{project: project, phase: phase} do
    assert {:ok, :milestone_failed} =
             Phases.close_phase(project, phase,
               needle: script([]),
               milestone: fn _, _ -> :failed end
             )

    refute_enqueued(worker: Worker)
  end

  test "the default config (the script on, the personas off) enqueues nothing (FAB-705.8)",
       %{project: project, phase: phase} do
    Application.delete_env(:factory, :simulated_users)
    {:ok, roadmap} = Phases.roadmap(project)

    assert SimulatedUsers.maybe_enqueue(project, roadmap, hd(roadmap["phases"])) == :disabled

    assert {:ok, :planned, %{phase: "P2"}} =
             Phases.close_phase(project, phase,
               needle: script([plan_answer("P2")]),
               milestone: fn _, _ -> :passed end
             )

    refute_enqueued(worker: Worker)
  end
end
