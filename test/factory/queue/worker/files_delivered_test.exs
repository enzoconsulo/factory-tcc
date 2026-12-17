defmodule Factory.Queue.Worker.FilesDeliveredTest do
  @moduledoc """
  R-Z36: a passed criterion whose command runs a file that was in the tree neither before nor after
  the command is failed as a delivery.
  """

  use Factory.QueueWorkerCase, async: false

  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Tasks.Task, as: TaskSchema

  @phrase "the file tests/x.test.js this command runs was not delivered"

  defp pass(command, files \\ %{}) do
    {task, root} = verifier_task!([{"proof", command}])
    Enum.each(files, fn {path, text} -> write(root, path, text) end)
    task = TaskSchema |> Repo.get!(task.id) |> Repo.preload([:project, :areas, :criteria])
    [mine | _] = MechanicalPass.mechanical_pass(task, :verifier, [])
    mine
  end

  test "a missing file the command runs fails a passed criterion as a delivery" do
    assert %{state: :failed, class: :delivery, output: output} =
             pass("node ok.js tests/x.test.js")

    assert output =~ @phrase
  end

  test "the file present: passes as before" do
    assert %{state: :passed} = pass("node ok.js tests/x.test.js", %{"tests/x.test.js" => ""})
  end

  test "a file the command creates passes" do
    gen = "require('fs').writeFileSync(process.argv[2], '')"
    assert %{state: :passed} = pass("node gen.js out.js", %{"gen.js" => gen})
  end

  test "a file the command removes passes" do
    del = "require('fs').unlinkSync(process.argv[2])"
    files = %{"del.js" => del, "old.js" => ""}
    assert %{state: :passed} = pass("node del.js old.js", files)
  end

  test "a command with no file is untouched" do
    assert %{state: :passed, class: class} = pass("node ok.js")
    refute class == :delivery
  end

  test "a criterion already failed keeps its own output, without the phrase" do
    assert %{state: :failed, output: output} = pass("node bad.js tests/x.test.js")
    refute output =~ "was not delivered"
  end
end
