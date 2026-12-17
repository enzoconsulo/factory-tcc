defmodule Factory.Planner.OrphansTest do
  @moduledoc """
  R-Z54 (FAB-407.5): in a replan, the work of the original that no substitute's areas cover goes
  to the LAST substitute, which waits for its siblings. Real git, scripted planner.
  """

  use Factory.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task
  alias Factory.Tools.Command

  defp git!(dir, args) do
    {:ok, %{code: 0, stdout: out}} = Command.run(dir, "git", args)
    String.trim(out)
  end

  defp write(root, path) do
    File.mkdir_p!(Path.dirname(Path.join(root, path)))
    File.write!(Path.join(root, path), path <> "\n")
  end

  # A project whose repo has `task/T-020` with `files`, and the original T-020 (blocked).
  defp setup_original!(files) do
    root = Path.join(System.tmp_dir!(), "orph-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    git!(root, ["init", "-b", "main"])
    git!(root, ["config", "user.email", "f@test.local"])
    git!(root, ["config", "user.name", "F"])
    write(root, "README.md")
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "initial"])
    git!(root, ["checkout", "-q", "-b", "task/T-020"])
    Enum.each(files, &write(root, &1))
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-m", "T-020: work"])
    git!(root, ["checkout", "-q", "main"])

    project =
      %Project{}
      |> Project.changeset(%{name: "orph-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    %Task{}
    |> Task.changeset(%{
      project_id: project.id,
      code: "T-020",
      title: "too big",
      status: :blocked,
      attempts: 3
    })
    |> Repo.insert!()
  end

  defp sub(id, area, deps \\ []) do
    %{
      "id" => id,
      "title" => "part #{id}",
      "goal" => "part #{id} exists",
      "context" => "ctx",
      "areas" => [area, "test/p#{id}_test.exs"],
      "criteria" => [%{"text" => "ok", "command" => "mix test test/p#{id}_test.exs"}],
      "dependencies" => deps,
      "specialist" => nil
    }
  end

  defp replan!(original, tasks, opts \\ [isolation: :worktree]) do
    block = %{
      type: :text,
      text: "```json\n#{Jason.encode!(%{"tasks" => tasks})}\n```\n"
    }

    {:ok, needle} = Fake.start(script: [Fake.response(blocks: [block])])
    {:ok, %{tasks: written}} = Planner.replan(original, "stuck", [needle: needle] ++ opts)
    Map.new(written, &{&1.code, &1})
  end

  defp areas(task), do: task |> Repo.preload(:areas) |> Map.fetch!(:areas) |> Enum.map(& &1.path)

  defp deps(task) do
    Repo.all(from d in Dependency, where: d.task_id == ^task.id, select: d.depends_on_id)
  end

  @work ["lib/a.ex", "lib/b.ex", "test/t_test.exs", "test/p1_test.exs", "test/p2_test.exs"]

  test "a. the orphan goes to the last substitute, which waits for the first" do
    original = setup_original!(@work)

    %{"T-020a" => s1, "T-020b" => s2} =
      replan!(original, [sub(1, "lib/a.ex"), sub(2, "lib/b.ex")])

    assert "test/t_test.exs" in areas(s2)
    refute "test/t_test.exs" in areas(s1)
    assert deps(s2) == [s1.id]
    assert deps(s1) == []
  end

  test "c. no orphan: no new dependency, no new area" do
    original = setup_original!(["lib/a.ex", "lib/b.ex", "test/p1_test.exs", "test/p2_test.exs"])

    %{"T-020a" => s1, "T-020b" => s2} =
      replan!(original, [sub(1, "lib/a.ex"), sub(2, "lib/b.ex")])

    assert deps(s2) == [] and deps(s1) == []
    assert areas(s2) == ["lib/b.ex", "test/p2_test.exs"]
  end

  test "d. a single substitute: as before" do
    # the range is 2..4; the rule needs two, and the shared mode has no branch to read
    original = setup_original!(@work)

    %{"T-020a" => s1, "T-020b" => s2} =
      replan!(original, [sub(1, "lib/a.ex"), sub(2, "lib/b.ex")], isolation: :shared)

    assert deps(s2) == [] and deps(s1) == []
    refute "test/t_test.exs" in areas(s2)
  end

  test "e. three substitutes: the orphan goes to the 3rd, which waits for the 1st and the 2nd" do
    original = setup_original!(["lib/c.ex" | @work])

    %{"T-020a" => s1, "T-020b" => s2, "T-020c" => s3} =
      replan!(original, [sub(1, "lib/a.ex"), sub(2, "lib/b.ex"), sub(3, "lib/c.ex")])

    assert "test/t_test.exs" in areas(s3)
    refute "test/t_test.exs" in areas(s1) or "test/t_test.exs" in areas(s2)
    assert Enum.sort(deps(s3)) == Enum.sort([s1.id, s2.id])
  end
end
