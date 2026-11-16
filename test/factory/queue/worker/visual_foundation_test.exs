defmodule Factory.Queue.Worker.VisualFoundationTest do
  @moduledoc """
  FAB-405.7 (R-V7): in a project with `_management/DESIGN.md`, the visual foundation task (the
  lowest code whose areas match `:visual_foundation_globs`, with no earlier one done) starts its
  first builder run on the builder's `reinforced` model; every other first run stays on `base`
  and the rework ladder is untouched.
  """

  use Factory.QueueWorkerCase, async: false

  alias Factory.Queue.Worker.Plan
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

    t2 = with_area!(project, "T-002", "src/styles/tokens.css")
    t3 = with_area!(project, "T-003", "src/pages/Home.tsx")
    t4 = with_area!(project, "T-004", "src/server/api.ts")
    %{t2: t2, t3: t3, t4: t4}
  end

  test "the foundation task's first run is reinforced, with the note; the others stay base",
       ctx do
    assert builder_plan(ctx.t2) == {"opus-5", @note}
    assert builder_plan(ctx.t3) == {"sonnet-5", nil}
    assert builder_plan(ctx.t4) == {"sonnet-5", nil}
  end

  test "with the foundation done, a later task on tokens.css runs on base", ctx do
    ctx.t2 |> Ecto.Changeset.change(status: :done) |> Repo.update!()
    t5 = with_area!(ctx.project, "T-005", "src/styles/tokens.css")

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

  test "the default globs and switch are in the config" do
    assert Application.get_env(:factory, :visual_foundation) == [enabled: true]
    globs = Application.get_env(:factory, :visual_foundation_globs)

    for glob <- ~w(**/tokens/** **/*.css **/layout* **/components/ui/**),
        do: assert(glob in globs)
  end

  defp with_area!(project, code, path) do
    task = task!(project, %{code: code, status: :ready})
    area!(task, path)
    task
  end

  defp load(task),
    do:
      TaskSchema |> Repo.get!(task.id) |> Repo.preload([:project, :specialist, :areas, :criteria])

  defp builder_plan(task) do
    {:ok, plan} = Plan.plan(load(task), :builder, dispatches_in_round: 0)
    {plan.model, plan.note}
  end
end
