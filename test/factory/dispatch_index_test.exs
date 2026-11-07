defmodule Factory.DispatchIndexTest do
  @moduledoc """
  The catalog index in the dispatch (FAB-707.18): present for every role, deterministic,
  ahead of the per-project blocks, and switchable off. Needs the database for the task.
  """

  use Factory.DataCase, async: true

  alias Factory.Catalog
  alias Factory.Dispatch
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Task

  @preloads [:project, :specialist, :areas, :criteria]

  setup do
    root = Path.join(System.tmp_dir!(), "dispatch-index-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "p-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    {:ok, project: project}
  end

  defp task!(project) do
    %Task{}
    |> Task.changeset(%{
      project_id: project.id,
      code: "T-#{100 + System.unique_integer([:positive])}",
      title: "build feature X",
      goal: "endpoint Y exists",
      context: "ctx"
    })
    |> Repo.insert!()
    |> Repo.reload!()
    |> Repo.preload(@preloads)
  end

  defp doctrine(task, role \\ :builder, opts \\ []) do
    opts = Keyword.merge([memory: false, profile: :none, gap: :none], opts)
    {:ok, prefix} = Dispatch.build(task, role, "role", opts)
    Enum.find(prefix.blocks, &(&1.kind == :doctrine)).text
  end

  defp index_of(text) do
    [block] = Regex.run(~r/<catalog-index>.*<\/catalog-index>/s, text)
    block
  end

  test "announces every active entry, id plus one line, ordered by id", %{project: project} do
    text = project |> task!() |> doctrine()

    ids =
      ~r/^- `([a-z0-9-]+)`: /m
      |> Regex.scan(index_of(text), capture: :all_but_first)
      |> List.flatten()

    assert ids == Enum.map(Catalog.summaries(), &elem(&1, 0))
    assert ids == Enum.sort(ids)
    assert index_of(text) =~ "- `node-core`: "
  end

  test "the index has the same bytes for two tasks and two stacks", %{project: project} do
    one = project |> task!() |> doctrine()

    other_project = project |> Project.changeset(%{stack: ["elixir"]}) |> Repo.update!()
    other = other_project |> task!() |> doctrine()

    assert index_of(one) == index_of(other)
  end

  test "it sits BEFORE the <knowledge> block, never after variable content", %{project: project} do
    project = project |> Project.changeset(%{stack: ["elixir"]}) |> Repo.update!()
    text = project |> task!() |> doctrine()

    {index_at, _} = :binary.match(text, "<catalog-index>")
    {knowledge_at, _} = :binary.match(text, "<knowledge>")
    assert index_at < knowledge_at
  end

  test "every role sees it, the gates included", %{project: project} do
    task = task!(project)

    for role <- [:builder, :verifier, :reviewer] do
      assert doctrine(task, role) =~ "<catalog-index>"
    end
  end

  test "opts[:index]: :none leaves it out", %{project: project} do
    refute project |> task!() |> doctrine(:builder, index: :none) =~ "<catalog-index>"
  end
end
