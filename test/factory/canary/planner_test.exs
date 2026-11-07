defmodule Factory.Canary.PlannerTest do
  @moduledoc """
  The planner arm of the canary (FAB-707.17) with the fake provider: both arms run, the plan is
  scored by deterministic checks, and the entry only reaches the WITH arm.
  """

  use Factory.DataCase, async: true

  @moduletag :capture_log

  alias Factory.Canary
  alias Factory.Provider.Fake

  @dir Path.expand("../../../priv/canaries/planner-scheduling", __DIR__)

  defp task_json(id, opts) do
    %{
      "id" => id,
      "title" => Keyword.get(opts, :title, "task #{id}"),
      "goal" => Keyword.get(opts, :goal, "part #{id}"),
      "context" => "",
      "areas" => ["lib/part_#{id}.ex"],
      "criteria" => [
        %{"text" => "ok #{id}", "command" => Keyword.get(opts, :command, "mix test")}
      ],
      "dependencies" => Keyword.get(opts, :dependencies, [])
    }
  end

  defp plan_response(tasks) do
    text = "```json\n#{Jason.encode!(%{"tasks" => tasks})}\n```"
    Fake.response(blocks: [%{type: :text, text: text}])
  end

  defp full_plan do
    # 8 tasks (new project minimum); covers every word of the canary except "cancel".
    words = ["service", "time slot", "confirm", "agenda", "double booking", "owner", "acceptance"]

    Enum.map(1..8, fn id ->
      task_json(id,
        title: Enum.at(words, rem(id, 7)),
        dependencies: if(id > 1, do: [id - 1], else: [])
      )
    end)
  end

  defp run(script, n) do
    {:ok, needle} = Fake.start(script: script)
    {Canary.run("node-core", n, dir: @dir, needle: needle, catalog: "priv/specialists"), needle}
  end

  test "both arms run the planner and the plan is scored by the deterministic checks" do
    {report, _} = run([plan_response(full_plan()), plan_response(full_plan())], 1)

    [run_with] = report.runs.with
    assert run_with.outcome == :planned
    passed = Map.new(run_with.criteria)
    assert passed["the planner returned a valid plan"]
    assert passed["every task has areas"]
    assert passed["tasks carry an executable (allowlisted) command criterion"]
    assert passed["dependencies exist and have no cycle"]
    assert passed["plan covers: service"]
    refute passed["plan covers: cancel"]
    assert report.arms.with.mean_score > 0.8
    assert report.arms.with.mean_score == report.arms.without.mean_score
    assert Canary.render(report) =~ "verdict:"
  end

  test "a refused plan scores zero" do
    {report, _} =
      run(
        [
          Fake.response(blocks: [%{type: :text, text: "no json"}]),
          Fake.response(blocks: [%{type: :text, text: "no json"}])
        ],
        1
      )

    assert report.arms.with.mean_score == 0.0
  end

  test "commands the allowlist refuses lower the executable-criteria check" do
    tasks = Enum.map(1..8, &task_json(&1, command: nil))
    checks = Canary.Planner.checks(persisted(tasks), [])
    refute Map.new(checks)["tasks carry an executable (allowlisted) command criterion"]
  end

  test "the entry is injected only in the WITH arm" do
    {_report, needle} = run([plan_response(full_plan()), plan_response(full_plan())], 1)

    [with_entry, without] =
      needle |> Fake.seen() |> Enum.map(fn request -> Enum.map_join(request.prefix, "
", & &1.text) end)

    assert with_entry =~ "<knowledge>"
    refute without =~ "<knowledge>"
  end

  test "the canary leaves nothing in the database" do
    before = Repo.aggregate(Factory.Tasks.Task, :count)
    run([plan_response(full_plan()), plan_response(full_plan())], 1)
    assert Repo.aggregate(Factory.Tasks.Task, :count) == before
  end

  # Plain maps shaped like the preloaded tasks (a nil command cannot go through the planner).
  defp persisted(tasks) do
    Enum.map(tasks, fn t ->
      %{
        id: t["id"],
        areas: Enum.map(t["areas"], &%{path: &1}),
        criteria: Enum.map(t["criteria"], &%{command: &1["command"], text: &1["text"]}),
        dependencies: [],
        title: t["title"],
        goal: t["goal"],
        context: ""
      }
    end)
  end
end
