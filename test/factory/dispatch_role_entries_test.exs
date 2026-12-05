defmodule Factory.DispatchRoleEntriesTest do
  @moduledoc """
  The `role-builder` catalog entries in the builder's dispatch (FAB-707.17, Q10d): they share
  the task-level ceiling of 2 with the area entries (area first, role fills), reach ONLY the
  builder, and never come with `entries: :none` or an explicit list.
  """

  use Factory.DataCase, async: true

  alias Factory.Dispatch
  alias Factory.Projects.Project
  alias Factory.Repo
  alias Factory.Tasks.Area
  alias Factory.Tasks.Task

  @preloads [:project, :specialist, :areas, :criteria]

  setup do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "dispatch-role-#{n}")
    catalog = Path.join(System.tmp_dir!(), "dispatch-role-cat-#{n}")
    File.mkdir_p!(root)
    File.mkdir_p!(catalog)

    on_exit(fn ->
      File.rm_rf(root)
      File.rm_rf(catalog)
    end)

    entry(catalog, "cli-design", "cli")
    entry(catalog, "interface", "ui")
    entry(catalog, "a11y-wcag", "ui")
    entry(catalog, "role-a", "role-builder")
    entry(catalog, "role-b", "role-builder")
    entry(catalog, "role-c", "role-builder")
    entry(catalog, "for-planner", "role-planner")

    project =
      %Project{}
      |> Project.changeset(%{name: "p-#{n}", path: root})
      |> Repo.insert!()

    {:ok, project: project, catalog: catalog}
  end

  defp entry(dir, id, labels) do
    File.write!(Path.join(dir, "#{id}.md"), """
    ---
    id: #{id}
    version: 1
    origin: "test"
    license: "MIT"
    reviewed: 2026-11-09
    remove-when: "never"
    proof: "none"
    labels: #{labels}
    ---

    BODY-OF-#{id}
    """)
  end

  defp task!(project, areas) do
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

    for path <- areas,
        do: %Area{} |> Area.changeset(%{task_id: task.id, path: path}) |> Repo.insert!()

    task |> Repo.reload!() |> Repo.preload(@preloads)
  end

  defp text(task, role, opts) do
    opts = Keyword.merge([memory: false, profile: :none, gap: :none, index: :none], opts)
    {:ok, prefix} = Dispatch.build(task, role, "role", opts)
    Enum.map_join(prefix.blocks, "\n", & &1.text)
  end

  test "the builder gets role-builder entries; no other role does", ctx do
    task = task!(ctx.project, [])

    built = text(task, :builder, directory: ctx.catalog)
    assert built =~ "BODY-OF-role-a"
    assert built =~ "BODY-OF-role-b"
    refute built =~ "BODY-OF-role-c"
    refute built =~ "BODY-OF-for-planner"

    for role <- [:verifier, :reviewer, :planner] do
      refute text(task, role, directory: ctx.catalog) =~ "BODY-OF-role-", "#{role}"
    end
  end

  test "area entries come first and the role entries fill the vacancies", ctx do
    task = task!(ctx.project, ["bin/tool.js"])

    assert Dispatch.entries(task, directory: ctx.catalog, gap: :none, role: :builder) ==
             ["cli-design", "role-a"]

    built = text(task, :builder, directory: ctx.catalog)
    assert built =~ "BODY-OF-cli-design"
    assert built =~ "BODY-OF-role-a"
    refute built =~ "BODY-OF-role-b"
  end

  test "the ceiling of 2 holds: two area entries leave no room for role entries", ctx do
    task = task!(ctx.project, ["src/app.tsx"])

    assert Dispatch.entries(task, directory: ctx.catalog, gap: :none, role: :builder) ==
             ["interface", "a11y-wcag"]

    refute text(task, :builder, directory: ctx.catalog) =~ "BODY-OF-role-"
  end

  test "a screen task keeps its 3 area entries whole (FAB-707.29), roles get no vacancy", ctx do
    entry(ctx.catalog, "design-system", "tokens")
    task = task!(ctx.project, ["src/pages/Cart.tsx", "src/styles/tokens.css"])

    assert Dispatch.entries(task, directory: ctx.catalog, gap: :none, role: :builder) ==
             ["interface", "a11y-wcag", "design-system"]

    built = text(task, :builder, directory: ctx.catalog)
    assert built =~ "BODY-OF-design-system"
    refute built =~ "BODY-OF-role-"
  end

  test "entries: :none and an explicit list never receive role entries", ctx do
    task = task!(ctx.project, [])

    refute text(task, :builder, directory: ctx.catalog, entries: :none) =~ "BODY-OF-"

    listed = text(task, :builder, directory: ctx.catalog, entries: ["cli-design"])
    assert listed =~ "BODY-OF-cli-design"
    refute listed =~ "BODY-OF-role-"

    assert Dispatch.entries(task, directory: ctx.catalog, role: :builder, entries: :none) == []

    assert Dispatch.entries(task, directory: ctx.catalog, role: :builder, entries: ["interface"]) ==
             ["interface"]
  end

  test "entries/2 without a role never adds role entries", ctx do
    task = task!(ctx.project, [])
    assert Dispatch.entries(task, directory: ctx.catalog, gap: :none) == []
  end
end
