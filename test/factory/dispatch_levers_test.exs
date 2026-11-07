defmodule Factory.DispatchLeversTest do
  @moduledoc """
  Lever L1 (FAB-707.23): the catalog index as a trigger - one "Use when" line per entry, only
  the entries NOT injected in this dispatch, deterministic for the same injected set, and the
  old index byte-for-byte when the lever is off.
  """

  use Factory.DataCase, async: true

  alias Factory.Catalog
  alias Factory.Dispatch
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Area
  alias Factory.Tasks.Task

  setup do
    root = Path.join(System.tmp_dir!(), "dispatch-levers-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)

    project =
      %Project{}
      |> Project.changeset(%{name: "p-#{System.unique_integer([:positive])}", path: root})
      |> Repo.insert!()

    task =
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
      |> Repo.preload([:project, :specialist, :areas, :criteria])

    {:ok, task: task}
  end

  defp index(task, opts) do
    opts = Keyword.merge([memory: false, profile: :none, gap: :none], opts)
    {:ok, prefix} = Dispatch.build(task, :builder, "role", opts)
    text = Enum.find(prefix.blocks, &(&1.kind == :doctrine)).text

    case Regex.run(~r/<catalog-index>.*<\/catalog-index>/s, text) do
      [block] -> block
      nil -> nil
    end
  end

  defp trigger_ids(block),
    do:
      ~r/^- `([a-z0-9-]+)` \x{2014} /mu
      |> Regex.scan(block, capture: :all_but_first)
      |> List.flatten()

  defp plain_ids(block),
    do: ~r/^- `([a-z0-9-]+)`: /m |> Regex.scan(block, capture: :all_but_first) |> List.flatten()

  test "each line is the id, an em dash and a 'Use when' trigger from the INDEX.md row", %{
    task: task
  } do
    block = index(task, levers: [:l1], entries: :none)

    for {id, summary} <- Catalog.summaries() do
      assert block =~ "- `#{id}` — Use when working on #{summary}"
    end

    assert block =~ "- `node-core` — Use when working on CLI, HTTP/WebSocket server"
    refute block =~ "- `node-core`: "
  end

  test "lists only the entries NOT injected, and no block when all of them are", %{task: task} do
    all = Enum.map(Catalog.summaries(), &elem(&1, 0))

    block = index(task, levers: [:l1], entries: ["node-core", "interface"])
    assert trigger_ids(block) == all -- ["node-core", "interface"]

    assert index(task, levers: [:l1], entries: all) == nil
  end

  test "the same injected set gives the same bytes; fewer injected, a bigger index", %{task: task} do
    a = index(task, levers: [:l1], entries: ["node-core"])
    assert a == index(task, levers: [:l1], entries: ["node-core"])
    assert byte_size(a) < byte_size(index(task, levers: [:l1], entries: :none))
  end

  test "the +1 entry chosen by the task's areas counts as injected too", %{task: task} do
    task = %{task | areas: [%Area{path: "src/App.tsx"}]}
    assert index(task, levers: []) =~ "- `interface`: "
    refute index(task, levers: [:l1]) =~ "- `interface` "
  end

  test "the lever off keeps the old index, injected entries included", %{task: task} do
    block = index(task, levers: [], entries: ["node-core"])
    assert "node-core" in plain_ids(block)
    refute block =~ "Use when"
  end
end
