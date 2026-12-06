defmodule Factory.Queue.Worker.CriteriaByProductsTest do
  @moduledoc """
  R-Z39: what the criterion's own command rewrites inside the task's areas is set aside in a named
  stash; work that was already loose before the criteria is left to the reviewer's check.
  """

  use Factory.QueueWorkerCase, async: false

  alias Factory.Queue.Worker.Judge
  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Tasks.Task, as: TaskSchema

  @stash "factory: T-001 criteria by-products"

  defp setup_task(command) do
    {task, root} = verifier_task!([{"proof", command}])
    write(root, "diag.txt", "first")
    write(root, "regen.js", "require('fs').writeFileSync('diag.txt', String(Math.random()))")
    write(root, "make.js", "require('fs').writeFileSync('new.txt', 'made')")
    area!(task, "diag.txt")
    area!(task, "new.txt")
    {:ok, _} = git(root, ["add", "-A"])
    {:ok, _} = git(root, ["commit", "-qm", "base"])
    {task |> Ecto.Changeset.change(code: "T-001") |> Repo.update!(), root}
  end

  defp run_pass(task) do
    task = TaskSchema |> Repo.get!(task.id) |> Repo.preload([:project, :areas, :criteria])
    [mine | _] = MechanicalPass.mechanical_pass(task, :verifier, [])
    {mine, task}
  end

  defp stashes(root) do
    {:ok, %{stdout: out}} = git(root, ["stash", "list"])
    out
  end

  test "a. a tracked file the command rewrites is set aside, the result is unchanged" do
    {task, root} = setup_task("node regen.js")
    assert {%{state: :passed}, task} = run_pass(task)
    assert Judge.uncommitted_areas(task) == []
    assert stashes(root) =~ @stash
    assert File.read!(Path.join(root, "diag.txt")) == "first"
  end

  test "b. a new untracked file the command creates is set aside" do
    {task, root} = setup_task("node make.js")
    assert {%{state: :passed}, task} = run_pass(task)
    assert Judge.uncommitted_areas(task) == []
    assert stashes(root) =~ @stash
  end

  test "c. work loose before the criteria is not touched" do
    {task, root} = setup_task("node ok.js")
    write(root, "diag.txt", "builder's unfinished work")
    assert {%{state: :passed}, task} = run_pass(task)
    assert Judge.uncommitted_areas(task) == ["diag.txt"]
    assert stashes(root) == ""
  end
end
