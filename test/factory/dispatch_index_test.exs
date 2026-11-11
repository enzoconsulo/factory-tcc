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
  alias Factory.Tasks.Area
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

  # Despite the name, this reads the TASK band: the catalog index rides there, after the code map
  # (FAB-303.1), because it varies with the injected entries.
  defp doctrine(task, role \\ :builder, opts \\ []) do
    opts = Keyword.merge([memory: false, profile: :none, gap: :none], opts)
    {:ok, prefix} = Dispatch.build(task, role, "role", opts)
    Enum.find(prefix.blocks, &(&1.kind == :task)).text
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

  test "it sits just before the task text, never after variable content", %{project: project} do
    text = project |> task!() |> doctrine()

    {index_at, _} = :binary.match(text, "<catalog-index>")
    {title_at, _} = :binary.match(text, "build feature X")
    assert index_at < title_at
  end

  test "it sits in the task band AFTER the code map, so the map keeps its cache", %{
    project: project
  } do
    {:ok, prefix} =
      Dispatch.build(task!(project), :builder, "role", memory: false, profile: :none, gap: :none)

    kinds = prefix.blocks |> Enum.map(& &1.kind)
    refute Enum.find(prefix.blocks, &(&1.kind == :doctrine)).text =~ "<catalog-index>"
    assert Enum.find(prefix.blocks, &(&1.kind == :task)).text =~ "<catalog-index>"
    assert kinds == [:tools, :doctrine, :index, :task]
  end

  test "tasks whose injected entries differ share the tools, doctrine and map bytes", %{
    project: project
  } do
    one = task!(project)
    other = task!(project)

    build = fn task, planned ->
      {:ok, prefix} =
        Dispatch.build(task, :builder, "role",
          memory: false,
          profile: :none,
          gap: :none,
          levers: [:l1],
          planned: planned
        )

      prefix
    end

    a = build.(one, %{project: [], task: []})
    b = build.(other, %{project: [], task: ["node-core"]})

    stable = fn prefix ->
      prefix.blocks
      |> Enum.filter(&(&1.kind in [:tools, :doctrine, :index]))
      |> Enum.map(& &1.text)
    end

    assert stable.(a) == stable.(b)

    refute Enum.find(a.blocks, &(&1.kind == :task)).text ==
             Enum.find(b.blocks, &(&1.kind == :task)).text
  end

  test "every role sees it, the gates included", %{project: project} do
    task = task!(project)

    for role <- [:builder, :verifier, :reviewer] do
      assert doctrine(task, role) =~ "<catalog-index>"
    end
  end

  describe "code map budget (FAB-303.1)" do
    setup %{project: project} do
      for n <- 1..60 do
        pad = String.pad_leading("#{n}", 2, "0")
        path = Path.join([project.path, "lib", "m#{pad}.ex"])
        File.mkdir_p!(Path.dirname(path))

        funs =
          Enum.map_join(1..10, "\n", fn f ->
            "  @doc \"Function #{f} of #{pad} does a thing.\"\n  def f#{f}, do: :ok"
          end)

        File.write!(path, "defmodule M#{pad} do\n  @moduledoc \"M #{pad}.\"\n#{funs}\nend\n")
      end

      :ok
    end

    defp map_text(task, opts \\ []) do
      {:ok, prefix} =
        Dispatch.build(
          task,
          :builder,
          "role",
          [memory: false, profile: :none, gap: :none] ++ opts
        )

      Enum.find(prefix.blocks, &(&1.kind == :index)).text
    end

    test "the default budget keeps the map under 24 KB with the task's area first", %{
      project: project
    } do
      task = task!(project)

      %Area{}
      |> Area.changeset(%{task_id: task.id, path: "lib/m60.ex"})
      |> Repo.insert!()

      task = Repo.preload(task, :areas, force: true)

      text = map_text(task)

      assert byte_size(text) <= 24_000
      assert text =~ "### `M60`"
      assert text =~ "more files omitted; use search/read]"
    end

    test "budget nil restores the whole map", %{project: project} do
      previous = Application.get_env(:factory, :code_map_budget_bytes)
      Application.put_env(:factory, :code_map_budget_bytes, nil)
      on_exit(fn -> restore(previous) end)

      text = project |> task!() |> map_text()

      assert byte_size(text) > 24_000
      refute text =~ "omitted"
    end

    defp restore(nil), do: Application.delete_env(:factory, :code_map_budget_bytes)
    defp restore(value), do: Application.put_env(:factory, :code_map_budget_bytes, value)
  end

  test "a Node project's index carries its file tree (FAB-303.2)", %{project: project} do
    System.cmd("git", ["init", "-q"], cd: project.path)

    for file <-
          ~w(package.json src/app.js src/routes/users.js node_modules/x/index.js coverage/a.json) do
      path = Path.join(project.path, file)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, "x")
    end

    File.write!(Path.join(project.path, ".gitignore"), "coverage/\n")

    text = project |> task!() |> map_text()

    assert text =~ "- `src/app.js`"
    assert text =~ "- `src/routes/users.js`"
    assert text =~ "- `package.json`"
    refute text =~ "node_modules"
    refute text =~ "coverage"
  end

  test "opts[:index]: :none leaves it out", %{project: project} do
    refute project |> task!() |> doctrine(:builder, index: :none) =~ "<catalog-index>"
  end
end
