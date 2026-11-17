defmodule Factory.Queue.Worker.VisualFoundationTest do
  @moduledoc """
  FAB-405.7 (R-V7): in a project with `_management/DESIGN.md`, the visual foundation task starts
  its first builder run on the builder's `reinforced` model; every other first run stays on
  `base` and the rework ladder is untouched.

  FAB-405.8 (R-Z2): a candidate is a task whose areas match `:visual_foundation_globs` AND that
  has at least one dependency. The scaffold (no dependency) is never one, even with `globals.css`
  and `layout.tsx` in its areas. The foundation is the lowest-code candidate not finished, while
  no lower candidate is `done` (a `cancelled` one does not count).
  """

  use Factory.QueueWorkerCase, async: false

  alias Factory.Queue.Worker.Plan
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task, as: TaskSchema

  @note "visual foundation: strong model on the first run"

  setup %{project: project} do
    File.mkdir_p!(Path.join(project.path, "_management"))
    File.write!(Path.join(project.path, "_management/DESIGN.md"), "# Design\n\n- radius: 8px\n")

    previous = Application.fetch_env(:factory, :visual_foundation)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:factory, :visual_foundation, value)
        :error -> Application.delete_env(:factory, :visual_foundation)
      end
    end)

    :ok
  end

  defp tokens_plan(%{project: project}) do
    t1 = with_areas!(project, "T-001", ["package.json"], [])
    t2 = with_areas!(project, "T-002", ["src/styles/tokens.css"], [t1])
    t3 = with_areas!(project, "T-003", ["src/pages/Home.tsx"], [t1])
    t4 = with_areas!(project, "T-004", ["src/server/api.ts"], [t1])
    %{t1: t1, t2: t2, t3: t3, t4: t4}
  end

  describe "a plan whose foundation lays tokens.css" do
    setup :tokens_plan

    test "the foundation task's first run is reinforced, with the note; the others stay base",
         ctx do
      assert builder_plan(ctx.t2) == {"opus-5", @note}
      assert builder_plan(ctx.t3) == {"sonnet-5", nil}
      assert builder_plan(ctx.t4) == {"sonnet-5", nil}
    end

    test "with the foundation done, a later task on tokens.css runs on base", ctx do
      ctx.t2 |> Ecto.Changeset.change(status: :done) |> Repo.update!()
      t5 = with_areas!(ctx.project, "T-005", ["src/styles/tokens.css"], [ctx.t1])

      assert builder_plan(t5) == {"sonnet-5", nil}
    end

    test "a project without DESIGN.md keeps the foundation on base", ctx do
      File.rm!(Path.join(ctx.project.path, "_management/DESIGN.md"))

      assert builder_plan(ctx.t2) == {"sonnet-5", nil}
    end

    test "`enabled: false` keeps the foundation on base", ctx do
      Application.put_env(:factory, :visual_foundation, enabled: false)

      assert builder_plan(ctx.t2) == {"sonnet-5", nil}
    end

    test "a rework of the foundation is the ladder's, as before", ctx do
      task = ctx.t2 |> Ecto.Changeset.change(status: :in_progress, attempts: 2) |> Repo.update!()

      Repo.insert!(%Factory.Tasks.Cycle{
        task_id: task.id,
        number: 1,
        role: "reviewer",
        outcome: "failed",
        report: "[high] src/styles/tokens.css:1 — x"
      })

      assert {"opus-5", "Ladder: " <> _} = builder_plan(task)
    end

    test "only the builder is reinforced: the verifier and the reviewer keep their model", ctx do
      assert {:ok, %{model: "haiku-4.5"}} = Plan.plan(load(ctx.t2), :verifier, [])
      assert {:ok, %{model: "sonnet-5"}} = Plan.plan(load(ctx.t2), :reviewer, [])
    end
  end

  test "the default globs and switch are in the config" do
    assert Application.get_env(:factory, :visual_foundation) == [enabled: true]
    globs = Application.get_env(:factory, :visual_foundation_globs)

    for glob <- ~w(**/tokens/** **/*.css **/layout* **/components/ui/**),
        do: assert(glob in globs)
  end

  describe "the shape of lojinha-3d: the scaffold carries globals.css, layout and a ui button" do
    setup %{project: project} do
      root =
        with_areas!(
          project,
          "T-101",
          ~w(package.json package-lock.json src/app/globals.css src/app/layout.tsx
             src/components/ui/button.tsx),
          []
        )

      base =
        with_areas!(project, "T-104", ~w(src/styles/tokens.css src/components/ui/card.tsx), [root])

      screen =
        with_areas!(project, "T-107", ~w(src/app/products/page.tsx src/app/shell.css), [base])

      %{root: root, base: base, screen: screen}
    end

    test "the scaffold plans on base; the first screen task with a dependency is reinforced",
         ctx do
      assert builder_plan(ctx.root) == {"sonnet-5", nil}
      assert builder_plan(ctx.base) == {"opus-5", @note}
    end

    test "with the scaffold done, the first screen task stays reinforced", ctx do
      mark!(ctx.root, :done)

      assert builder_plan(ctx.base) == {"opus-5", @note}
    end

    test "with the foundation done, the next screen task runs on base", ctx do
      mark!(ctx.root, :done)
      mark!(ctx.base, :done)

      assert builder_plan(ctx.screen) == {"sonnet-5", nil}
    end

    test "a cancelled foundation hands the reinforced model to its replacement", ctx do
      mark!(ctx.root, :done)
      mark!(ctx.base, :cancelled)

      replacement =
        with_areas!(
          ctx.project,
          "T-104a",
          ~w(src/styles/tokens.css src/components/ui/card.tsx),
          [ctx.root]
        )

      assert builder_plan(replacement) == {"opus-5", @note}
    end

    test "without DESIGN.md nobody is reinforced", ctx do
      File.rm!(Path.join(ctx.project.path, "_management/DESIGN.md"))

      for task <- [ctx.root, ctx.base, ctx.screen],
          do: assert(builder_plan(task) == {"sonnet-5", nil})
    end
  end

  defp with_areas!(project, code, paths, depends_on) do
    task = task!(project, %{code: code, status: :ready})
    Enum.each(paths, &area!(task, &1))
    Enum.each(depends_on, &Repo.insert!(%Dependency{task_id: task.id, depends_on_id: &1.id}))
    task
  end

  defp mark!(task, status),
    do: task |> Ecto.Changeset.change(status: status) |> Repo.update!()

  defp load(task),
    do:
      TaskSchema |> Repo.get!(task.id) |> Repo.preload([:project, :specialist, :areas, :criteria])

  defp builder_plan(task) do
    {:ok, plan} = Plan.plan(load(task), :builder, dispatches_in_round: 0)
    {plan.model, plan.note}
  end
end
