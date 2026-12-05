defmodule Factory.Queue.Worker.PackagePassTest do
  @moduledoc """
  R-Z33: the task that writes the delivery package (`DEPLOY.md` in its areas) is checked, in the
  verifier's mechanical pass, by the milestone's rule on the package files of its own areas.
  """

  use Factory.QueueWorkerCase, async: false

  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Tasks.Task, as: TaskSchema

  @bad_deploy "# Deploy\n\nJust run it.\n"
  @good_deploy "# Deploy\n\n1. Build.\n2. Copy.\n3. Start.\n"

  defp pass(files, areas, domain \\ nil) do
    root = git_root!()
    Enum.each(files, fn {path, text} -> write(root, path, text) end)
    task = task!(project_at!(root, domain), %{status: :in_testing, attempts: 0})
    Enum.each(areas, &area!(task, &1))
    task = TaskSchema |> Repo.get!(task.id) |> Repo.preload([:project, :areas, :criteria])
    MechanicalPass.mechanical_pass(task, :verifier, [])
  end

  defp package(results), do: Enum.filter(results, &(&1.command == "delivery package"))

  test "a deploy with no numbered step fails with the Delivery's detail" do
    results = pass(%{"DEPLOY.md" => @bad_deploy}, ["DEPLOY.md", ".env.example"])
    assert [%{state: :failed, implicit: true, output: output}] = package(results)
    assert output =~ "DEPLOY.md has 0 numbered step(s)"
  end

  test "the right package in its areas passes, with no CHECKLIST.md in the project" do
    files = %{"DEPLOY.md" => @good_deploy, ".env.example" => "A=1\n"}
    assert [] = package(pass(files, ["DEPLOY.md", ".env.example"]))
  end

  test "a task without DEPLOY.md in its areas is not checked" do
    assert [] = package(pass(%{"README.md" => "# App\n"}, ["README.md"]))
  end

  test "a package file outside the task's areas is not charged to it" do
    files = %{"DEPLOY.md" => @good_deploy, "src/a.js" => "process.env.NEEDED;\n"}
    assert [] = package(pass(files, ["DEPLOY.md"]))
  end

  test "the generic track is not checked" do
    assert [] = package(pass(%{"DEPLOY.md" => @bad_deploy}, ["DEPLOY.md"], "presentation"))
  end

  test "the corrective of the package (all package files in its areas) is failed by the machine" do
    results = pass(%{"DEPLOY.md" => @bad_deploy}, Factory.Delivery.package_files())
    assert Enum.any?(package(results), &(&1.state == :failed and &1.output =~ "DEPLOY.md"))
  end
end
