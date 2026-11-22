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

    for glob <- ~w(**/tokens/** **/*.css **/layout* **/components/ui/** **/styles* **/colors*
                   **/palette* **/typography*),
        do: assert(glob in globs)
  end

  # R-U9: a tokens file inside a theme folder is the foundation; an auth tokens file is not, and
  # being lower it does not take the theme's place.
  test "src/theme/tokens.ts is the foundation; src/auth/tokens.ts is not", %{project: project} do
    root = with_areas!(project, "T-001", ~w(package.json), [])
    auth = with_areas!(project, "T-002", ~w(src/auth/tokens.ts), [root])
    theme = with_areas!(project, "T-003", ~w(src/theme/tokens.ts), [root])

    refute Plan.visual_foundation?(load(auth))
    assert Plan.visual_foundation?(load(theme))
  end

  # FAB-707.37 (R-U3): the foundation in any stack, here a terminal app in Go.
  describe "a terminal project whose foundation is internal/ui/theme.go" do
    setup %{project: project} do
      root = with_areas!(project, "T-001", ~w(go.mod cmd/tool/main.go internal/ui/theme.go), [])

      theme =
        with_areas!(project, "T-002", ~w(internal/ui/theme.go internal/ui/colors.go), [root])

      %{root: root, theme: theme}
    end

    test "the theme task with a dependency is the foundation; the skeleton is not", ctx do
      assert builder_plan(ctx.theme) == {"opus-5", @note}
      assert builder_plan(ctx.root) == {"sonnet-5", nil}
    end
  end

  test "styles, colors, palette and typography files are foundation paths in any stack",
       %{project: project} do
    root = with_areas!(project, "T-001", ~w(pubspec.yaml), [])

    for {path, n} <-
          Enum.with_index(
            ~w(lib/styles.dart app/colors.py src/Palette.kt src/Theme.kt
                                         lib/typography.dart),
            2
          ) do
      task = with_areas!(project, "T-00#{n}", [path], [root])
      assert Plan.visual_foundation?(load(task)), path
      # A cancelled earlier candidate does not count: the next path is judged alone.
      mark!(task, :cancelled)
    end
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

  # FAB-405.8 (R-Z11): "lowest code" is the order of the WHOLE code (number, then suffix), so the
  # substitutes of a replan are ordered among themselves and only one of them is the foundation.
  test "codes are ordered by number, then suffix" do
    ordered = ~w(T-005 T-005a T-005b T-005c T-006 T-010 T-010a)

    for shuffled <- [Enum.reverse(ordered), Enum.shuffle(ordered), ~w(T-010a T-005c T-006 T-005
                                                                        T-010 T-005b T-005a)],
        do: assert(Enum.sort_by(shuffled, &Plan.code_key/1) == ordered)
  end

  describe "the shape of a replan: T-005 cancelled, its substitutes T-005a..c" do
    setup %{project: project} do
      root = with_areas!(project, "T-001", ~w(package.json src/app/globals.css), [])
      mark!(root, :done)
      original = with_areas!(project, "T-005", ~w(src/styles/tokens.css), [root])
      mark!(original, :cancelled)
      first = with_areas!(project, "T-005a", ~w(src/server/api.ts), [root])
      older = with_areas!(project, "T-005b", ~w(src/styles/tokens.css src/app/shell.css), [first])
      younger = with_areas!(project, "T-005c", ~w(src/app/products/page.css), [first])
      %{older: older, younger: younger}
    end

    test "the older sibling done: the younger is not the foundation", ctx do
      mark!(ctx.older, :done)

      refute Plan.visual_foundation?(load(ctx.younger))
    end

    test "both siblings open: only the lower code is the foundation", ctx do
      assert Plan.visual_foundation?(load(ctx.older))
      refute Plan.visual_foundation?(load(ctx.younger))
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
