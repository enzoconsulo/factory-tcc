defmodule Factory.Canary.Planner do
  @moduledoc """
  The planner arm of `Factory.Canary` (FAB-707.17): does a `role-planner` catalog entry make the
  PLAN better? A mini-project with `"role": "planner"` in `canary.json` has no `seed/` or
  `hidden/`; its `goal` is the client's request and each execution is one real
  `Factory.Planner.plan/3` call (`entries: [entry]` in the WITH arm, `entries: :none` in the
  WITHOUT arm).

  The plan is scored by deterministic checks in Elixir, never by a shell command or a model:
  the planner accepted the plan, every task has areas, at least 80% of the tasks
  carry a command criterion the allowlist accepts (the sensor of FAB-407.10), the task count is
  in 1..12, the dependencies point at existing tasks and have no cycle, and each
  `"plan_covers"` item of `canary.json` (alternatives separated by `|`) appears in the text of
  the plan. The write runs inside a transaction that is rolled back, so the canary leaves
  nothing in the database (it does need the database, like any `Factory.Planner` call).
  """

  alias Factory.Criteria.Allowlist
  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Repo

  @min_fraction 0.8
  @range 1..12

  @doc "One execution: `%{outcome, criteria: [{check text, passed?}], ...}` (shape of `Factory.Canary`)."
  @spec execute(map(), [String.t()] | :none, keyword()) :: map()
  def execute(spec, entries, opts) do
    root = Path.join(System.tmp_dir!(), "canary-plan-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    plan_opts =
      [entries: entries, directory: Keyword.get(opts, :catalog, "priv/specialists")] ++
        Keyword.take(opts, [:needle, :model, :max_turns])

    try do
      {:error, {:scored, outcome, tasks}} =
        Repo.transaction(
          fn ->
            project =
              %Project{}
              |> Project.changeset(%{
                name: "canary-plan-#{System.unique_integer([:positive])}",
                path: root
              })
              |> Repo.insert!()

            {outcome, tasks} =
              case Planner.plan(spec["goal"], project, plan_opts) do
                {:ok, %{tasks: tasks}} ->
                  {:planned, Repo.preload(tasks, [:areas, :criteria, :dependencies])}

                {:error, _reason} ->
                  {:refused, []}
              end

            Repo.rollback({:scored, outcome, tasks})
          end,
          timeout: :infinity
        )

      %{
        outcome: outcome,
        criteria: checks(tasks, Map.get(spec, "plan_covers", [])),
        requested: [],
        hinted: [],
        input_tokens: 0,
        cache_read: 0,
        cost_usd: 0.0
      }
    after
      File.rm_rf(root)
    end
  end

  @doc "The checks of a plan (list of persisted tasks, preloaded) as `{text, passed?}`; `[]` fails all."
  @spec checks([map()], [String.t()]) :: [{String.t(), boolean()}]
  def checks(tasks, covers) do
    planned? = tasks != []

    [
      {"the planner returned a valid plan", planned?},
      {"every task has areas", planned? and Enum.all?(tasks, &(&1.areas != []))},
      {"tasks carry an executable (allowlisted) command criterion",
       planned? and fraction(tasks, &executable?/1) >= @min_fraction},
      {"task count within 1..12", length(tasks) in @range},
      {"dependencies exist and have no cycle", planned? and graph_ok?(tasks)}
    ] ++ Enum.map(covers, &{"plan covers: #{&1}", planned? and covers?(tasks, &1)})
  end

  defp fraction(tasks, fun), do: Enum.count(tasks, fun) / length(tasks)

  defp executable?(task),
    do: Enum.any?(task.criteria, &match?({:ok, _}, Allowlist.check(&1.command)))

  # Kahn: every dependency target exists and the graph drains completely.
  defp graph_ok?(tasks) do
    ids = MapSet.new(tasks, & &1.id)
    edges = Map.new(tasks, &{&1.id, Enum.map(&1.dependencies, fn d -> d.depends_on_id end)})

    Enum.all?(edges, fn {_id, deps} -> Enum.all?(deps, &(&1 in ids)) end) and drain(edges)
  end

  defp drain(edges) when map_size(edges) == 0, do: true

  defp drain(edges) do
    {free, blocked} = Enum.split_with(edges, fn {_id, deps} -> deps == [] end)
    done = Enum.map(free, &elem(&1, 0))

    free != [] and
      blocked |> Map.new(fn {id, deps} -> {id, deps -- done} end) |> drain()
  end

  defp covers?(tasks, alternatives) do
    text = tasks |> Enum.map_join(" ", &plan_text/1) |> String.downcase()
    alternatives |> String.split("|") |> Enum.any?(&String.contains?(text, String.downcase(&1)))
  end

  defp plan_text(task) do
    Enum.join(
      [task.title, task.goal, task.context] ++
        Enum.map(task.areas, & &1.path) ++ Enum.map(task.criteria, & &1.text),
      " "
    )
  end
end
