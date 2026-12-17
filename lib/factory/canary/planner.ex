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
  the plan. `"plan_requires"` switches on the stricter checks: `concrete_criteria` (in at least
  60% of the tasks a criterion with an allowlisted command AND concrete data: a number, a
  quoted/backticked value or an input -> output example in its text, or a number/quoted value
  in the arguments of its command; "works correctly" never counts) and
  `persona_before_ui` (a persona/journey task that every UI task depends on, transitively),
  `invariant_proof` (a criterion that repeats an action and expects refusal, with a command),
  `riskiest_first` (a validation/assumption task with no dependencies that at least half of the
  other tasks depend on, directly or not) and `assumption_threshold` (a criterion of a
  validation with a go/no-go number and a command),
  `edge_criteria` (error/edge criteria with a command in at least 2 tasks) and `boundary_proof`
  (a criterion that acts as the wrong actor and expects refusal, with a command). The write runs inside a transaction that is rolled back, so the canary leaves
  nothing in the database (it does need the database, like any `Factory.Planner` call).
  """

  alias Factory.Canary
  alias Factory.Canary.QuotaWait
  alias Factory.Criteria.Allowlist
  alias Factory.Planner
  alias Factory.Projects.Project
  alias Factory.Repo

  @raw_key {__MODULE__, :raw}
  @min_fraction 0.8
  @concrete_fraction 0.6
  @range 1..12
  @persona ~r/persona|journey|user flow/
  @repeat ~r/(twice|second|again|same|duplicate|overlap|already|concurrent|simultaneous)/
  @refusal ~r/(reject|refus|den(y|ied)|403|401|forbidden|409|422|conflict|taken|error|fail|not allowed|unavailable)/
  @edge ~r/(past|empty|blank|invalid|missing|unknown|not found|404|expired|zero|negative|maximum|too long|cancelled twice|already cancelled)/
  @actor ~r/(another user|other user|not the owner|wrong user|unauthori[sz]ed|forbidden|403|401|anonymous|without permission|non-admin)/
  @ui ~r/\b(ui|screen|page|form|template|liveview|html|component|view)\b/
  @validation ~r/(assumption|hypothes|validat|pilot|prototype|spike|smoke test|interview|survey|waitlist|demand|experiment|feasibility|willing)/
  @threshold ~r/(\b(at least|at most|no more than|fewer than|more than|over|under|below|above)\b|>=|<=|[≥≤><]|\d+\s*%|\d+\s+(of|out of)\b)/u

  @doc "One execution: `%{outcome, criteria: [{check text, passed?}], ...}` (shape of `Factory.Canary`)."
  @spec execute(map(), [String.t()] | :none, keyword()) :: map()
  def execute(spec, entries, opts) do
    root = Path.join(System.tmp_dir!(), "canary-plan-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    plan_opts =
      [
        entries: entries,
        directory: Keyword.get(opts, :catalog, "priv/specialists"),
        width_review: false
      ] ++
        Keyword.take(opts, [:needle, :model, :max_turns])

    try do
      result =
        scored(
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
                case Planner.plan(
                       spec["goal"],
                       project,
                       plan_opts ++
                         [
                           on_invalid: fn raw, _reason -> Process.put(@raw_key, raw) end,
                           on_response: fn raw -> Process.put(@raw_key, raw) end
                         ]
                     ) do
                  {:ok, %{tasks: tasks}} ->
                    tasks = Repo.preload(tasks, [:areas, :criteria, :dependencies])
                    keep_plan(spec, opts, tasks, Process.get(@raw_key))
                    {:planned, tasks}

                  {:error, {:provider, {:quota, reopens_at}}} ->
                    Repo.rollback({:quota_wall, reopens_at})

                  # No answer is not a measurement: dumped, then the canary stops (FAB-707.17).
                  {:error, {:provider, reason} = error} ->
                    dump_refusal(spec, opts, error, Process.delete(@raw_key))
                    Repo.rollback({:unmeasured, reason})

                  {:error, reason} ->
                    dump_refusal(spec, opts, reason, Process.delete(@raw_key))
                    {:refused, []}
                end

              Repo.rollback({:scored, outcome, tasks})
            end,
            timeout: :infinity
          )
        )

      case result do
        {:unmeasured, reason} -> %{outcome: :error, error_reason: reason}
        {outcome, tasks} -> grade(spec, opts, outcome, tasks)
      end
    after
      File.rm_rf(root)
    end
  end

  defp grade(spec, opts, outcome, tasks) do
    detailed =
      checks_detailed(
        tasks,
        Map.get(spec, "plan_covers", []),
        Map.get(spec, "plan_requires", [])
      )

    _ = record_failures(spec, opts, detailed)

    %{
      outcome: outcome,
      criteria: Enum.map(detailed, fn {text, passed?, _why} -> {text, passed?} end),
      requested: [],
      hinted: [],
      input_tokens: 0,
      cache_read: 0,
      cost_usd: 0.0
    }
  end

  # `--keep` (FAB-707.17): the plan of the run as JSON and the model's raw answer, next to the trees
  # of the builder arm: `<dir>/canary-keep/<id>/<arm>-<n>/plan.json` and `raw.txt`.
  defp keep_plan(spec, opts, tasks, raw) do
    if opts[:keep] do
      dest = Canary.keep_path(spec, opts)
      _ = File.rm_rf(dest)
      File.mkdir_p!(dest)
      File.write!(Path.join(dest, "plan.json"), Jason.encode!(plan_json(tasks), pretty: true))
      File.write!(Path.join(dest, "raw.txt"), raw || "")
      IO.puts("canary: run plan kept at #{dest}")
    end
  end

  @doc false
  def plan_json(tasks) do
    %{
      "tasks" =>
        Enum.map(tasks, fn t ->
          %{
            "id" => t.id,
            "title" => t.title,
            "goal" => t.goal,
            "context" => t.context,
            "areas" => Enum.map(t.areas, & &1.path),
            "criteria" => Enum.map(t.criteria, &%{"text" => &1.text, "command" => &1.command}),
            "dependencies" => Enum.map(t.dependencies, & &1.depends_on_id)
          }
        end)
    }
  end

  # Each failed check goes to `canary-fail-<id>-<arm>.txt`, with the reason, like the builder's.
  # A refused plan (no tasks) is explained by the `canary-invalid-*` dump, so only the first check
  # is written for it, not nine copies of the same cause.
  defp record_failures(spec, opts, detailed) do
    for {text, false, why} <- detailed do
      Canary.record_check_failure(
        spec,
        opts,
        text,
        "(deterministic check, Factory.Canary.Planner)",
        why
      )
    end
  end

  # The transaction always rolls back; the quota wall leaves the arm so it can wait and repeat.
  defp scored({:error, {:scored, outcome, tasks}}), do: {outcome, tasks}
  defp scored({:error, {:quota_wall, reopens_at}}), do: QuotaWait.wall!(reopens_at)
  defp scored({:error, {:unmeasured, _reason} = unmeasured}), do: unmeasured

  # EVERY refusal (parse, provider error, write failure) goes to
  # `<dir>/canary-invalid-<id>-<timestamp>.txt` (`:invalid_dir`, default the tmp dir) with the
  # full reason and, when the model answered, its RAW answer (captured by `on_invalid` in the
  # process dictionary, since `Planner.plan/3` returns only the reason). The path is printed to
  # stderr: a refused plan zeroes every criterion, so it must be diagnosable.
  defp dump_refusal(spec, opts, reason, raw) do
    dir = Keyword.get(opts, :invalid_dir, System.tmp_dir!())
    id = spec["dir"] |> to_string() |> Path.basename()
    stamp = System.os_time(:millisecond)

    path =
      Path.join(dir, "canary-invalid-#{id}-#{stamp}-#{System.unique_integer([:positive])}.txt")

    reason_text = inspect(reason, limit: :infinity, printable_limit: :infinity)
    raw_text = if raw, do: "\n\n--- raw response ---\n#{raw}\n", else: "\n\n(no raw response)\n"
    _ = File.mkdir_p(dir)
    _ = File.write(path, "reason: #{reason_text}#{raw_text}")
    IO.puts(:stderr, "canary: refused plan dumped to #{path}")
  end

  @doc "The checks of a plan (list of persisted tasks, preloaded) as `{text, passed?}`; `[]` fails all."
  @spec checks([map()], [String.t()], [String.t()]) :: [{String.t(), boolean()}]
  def checks(tasks, covers, requires \\ []),
    do: tasks |> checks_detailed(covers, requires) |> Enum.map(fn {t, p, _} -> {t, p} end)

  @doc "`checks/3` with the reason each one failed: `{text, passed?, why}` (`why` is empty when it passed)."
  @spec checks_detailed([map()], [String.t()], [String.t()]) ::
          [{String.t(), boolean(), String.t()}]
  def checks_detailed(tasks, covers, requires \\ []) do
    planned? = tasks != []
    n = length(tasks)

    base = [
      {"the planner returned a valid plan", planned?,
       "no plan was accepted (see canary-invalid-*)"},
      {"every task has areas", planned? and Enum.all?(tasks, &(&1.areas != [])),
       "tasks without areas: #{titles(Enum.filter(tasks, &(&1.areas == [])))}"},
      {"tasks carry an executable (allowlisted) command criterion",
       planned? and fraction(tasks, &executable?/1) >= @min_fraction,
       "#{Enum.count(tasks, &executable?/1)}/#{n} tasks have an allowlisted command (need 80%); " <>
         "without: #{titles(Enum.reject(tasks, &executable?/1))}"},
      {"task count within 1..12", n in @range, "#{n} tasks"},
      {"dependencies exist and have no cycle", planned? and graph_ok?(tasks),
       "a dependency points at a missing task or the graph has a cycle"}
    ]

    covered =
      Enum.map(covers, fn alt ->
        {"plan covers: #{alt}", planned? and covers?(tasks, alt),
         "none of [#{alt}] appears in the text of the plan"}
      end)

    required =
      Enum.map(requires, fn req ->
        {require_text(req), planned? and requirement?(req, tasks), require_why(req, tasks)}
      end)

    Enum.map(base ++ covered ++ required, fn
      {text, true, _} -> {text, true, ""}
      {text, false, why} -> {text, false, why}
    end)
  end

  defp titles(tasks), do: Enum.map_join(tasks, "; ", &"#{&1.id}: #{&1.title}")

  defp require_why("concrete_criteria", tasks) do
    ok =
      Enum.filter(tasks, fn t -> Enum.any?(t.criteria, &(command_ok?(&1) and concrete?(&1))) end)

    rest = tasks -- ok

    "#{length(ok)}/#{length(tasks)} tasks have an allowlisted command criterion with concrete data (need 60%). " <>
      "Without: " <>
      Enum.map_join(rest, " | ", fn t ->
        "#{t.id}: " <>
          Enum.map_join(t.criteria, " ; ", &"[#{&1.text}] `#{&1.command}`")
      end)
  end

  defp require_why(req, tasks),
    do: "requirement #{req} not met by any of #{length(tasks)} tasks: #{titles(tasks)}"

  # What a generic planner tends to skip, switched on per canary by `"plan_requires"`.
  defp require_text("concrete_criteria"),
    do:
      "most tasks have a criterion with concrete data (a number or a quoted value) and a command"

  defp require_text("persona_before_ui"),
    do: "a persona/journey task exists and every UI task depends on it"

  defp require_text("invariant_proof"),
    do:
      "a criterion tries to break an invariant (repeated action) and expects refusal, with a command"

  defp require_text("riskiest_first"),
    do:
      "a validation task with no dependencies (the riskiest assumption) comes before at least half of the build tasks"

  defp require_text("assumption_threshold"),
    do: "a validation criterion states a go/no-go number, with a command"

  defp require_text("edge_criteria"),
    do: "edge or error cases are criteria of their own, with a command, in at least 2 tasks"

  defp require_text("boundary_proof"),
    do: "a criterion acts as the wrong actor and expects refusal, with a command"

  defp requirement?("riskiest_first", tasks) do
    {validation, build} = Enum.split_with(tasks, &Regex.match?(@validation, head_text(&1)))
    deps = Map.new(tasks, &{&1.id, Enum.map(&1.dependencies, fn d -> d.depends_on_id end)})

    build != [] and
      Enum.any?(validation, fn v ->
        Map.get(deps, v.id, []) == [] and
          Enum.count(build, &(v.id in ancestors(&1.id, deps, []))) * 2 >= length(build)
      end)
  end

  defp requirement?("assumption_threshold", tasks),
    do:
      any_criterion?(tasks, fn text ->
        Regex.match?(@validation, text) and Regex.match?(@threshold, text) and
          Regex.match?(~r/\d/, text)
      end)

  defp requirement?("invariant_proof", tasks),
    do: any_criterion?(tasks, &(Regex.match?(@repeat, &1) and Regex.match?(@refusal, &1)))

  defp requirement?("boundary_proof", tasks),
    do: any_criterion?(tasks, &(Regex.match?(@actor, &1) and Regex.match?(@refusal, &1)))

  defp requirement?("edge_criteria", tasks) do
    Enum.count(tasks, fn task ->
      Enum.any?(task.criteria, &(command_ok?(&1) and Regex.match?(@edge, down(&1.text))))
    end) >= 2
  end

  defp requirement?("concrete_criteria", tasks) do
    fraction(tasks, fn task ->
      Enum.any?(task.criteria, &(command_ok?(&1) and concrete?(&1)))
    end) >= @concrete_fraction
  end

  defp requirement?("persona_before_ui", tasks) do
    ui = Enum.filter(tasks, &Regex.match?(@ui, head_text(&1)))
    personas = Enum.filter(tasks, &Regex.match?(@persona, head_text(&1)))
    deps = Map.new(tasks, &{&1.id, Enum.map(&1.dependencies, fn d -> d.depends_on_id end)})

    ui != [] and
      Enum.any?(personas, fn p ->
        Enum.all?(ui, &(&1.id == p.id or p.id in ancestors(&1.id, deps, [])))
      end)
  end

  defp ancestors(id, deps, seen) do
    Enum.reduce(Map.get(deps, id, []), seen, fn dep, acc ->
      if dep in acc, do: acc, else: ancestors(dep, deps, [dep | acc])
    end)
  end

  defp any_criterion?(tasks, fun),
    do:
      Enum.any?(tasks, fn task ->
        Enum.any?(task.criteria, &(command_ok?(&1) and fun.(down(&1.text))))
      end)

  # Data in the text, or a literal in the command's arguments (the runner itself and path
  # digits such as `python3` / `test_2.py` do not count).
  defp concrete?(criterion) do
    args = criterion.command |> to_string() |> String.split(~r/\s+/, parts: 2) |> Enum.at(1, "")

    Regex.match?(~r/\d|["'`]|->|=>|→/u, criterion.text || "") or
      Regex.match?(~r/["']|(?<![\w.\/-])\d+(?![\w])/, args)
  end

  defp command_ok?(criterion), do: match?({:ok, _}, Allowlist.check(criterion.command))
  defp down(text), do: String.downcase(text || "")

  defp head_text(task), do: String.downcase(task.title <> " " <> task.goal)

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
