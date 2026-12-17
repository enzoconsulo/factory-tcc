defmodule Factory.Milestone.ScreensCorrectiveTest do
  @moduledoc """
  R-U11 (FAB-705.7): the corrective the milestone's `gate:screens` gives birth to proves itself
  with that same command, which exits 0 without writing the screens too. Its verifier's
  mechanical pass (`Factory.Queue.Worker.MechanicalPass`) then checks the files in the task's
  tree with the milestone's own `Factory.Milestone.Gates.missing_screens/3`.
  """

  use Factory.QueueWorkerCase, async: true

  alias Factory.Milestone.Gates
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Tasks.Task, as: TaskSchema

  @quality %{"screens" => "stage", "pages" => ["main", "detail"], "widths" => []}

  defp corrective!(root, script) do
    write(root, "gates/screens.js", script)

    roadmap = %{"quality" => @quality, "phases" => [%{"id" => "P1", "interface" => true}]}
    write(root, "_management/conception/roadmap.json", Jason.encode!(roadmap))
    _path = Gates.write_contract(roadmap, nil, root, %{"id" => "P1"})

    project = project_at!(root)
    task = task!(project, %{status: :in_testing, attempts: 0, title: "P1 fix: gate screens"})
    criterion_with_command!(task, "screens: main, detail", "node gates/screens.js")

    phase =
      Repo.insert!(
        Phase.changeset(%Phase{}, %{project_id: project.id, version: "P1", position: 1})
      )

    Repo.insert!(
      Milestone.changeset(%Milestone{}, %{
        phase_id: phase.id,
        title: "fix: gate screens",
        task_code: task.code,
        position: 1,
        corrective: true
      })
    )

    TaskSchema |> Repo.get!(task.id) |> Repo.preload([:project, :areas, :criteria])
  end

  defp screens_result(results),
    do: Enum.find(results, &(&1.command == "node gates/screens.js"))

  test "the command exits 0 and writes nothing: failed as a delivery, naming the screens" do
    task = corrective!(git_root!(), "process.exit(0);\n")

    results = MechanicalPass.mechanical_pass(task, :verifier, [])

    assert %{state: :failed, class: :delivery, output: output} = screens_result(results)
    assert output =~ "main, detail"
  end

  test "the command writes the files: passed" do
    script = """
    const fs = require("fs");
    const path = require("path");
    const c = JSON.parse(fs.readFileSync("_management/conception/quality-gates.json", "utf8"));
    for (const name of c.screens.names) fs.writeFileSync(path.join(c.screens.dir, name + ".txt"), "x");
    """

    task = corrective!(git_root!(), script)

    results = MechanicalPass.mechanical_pass(task, :verifier, [])

    assert %{state: :passed} = screens_result(results)
  end
end
