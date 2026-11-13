defmodule Factory.Canary do
  @moduledoc """
  A lean A/B canary: does ONE catalog entry make the builder deliver better? The results that
  justify the catalog (n=10 runs per arm, 7 entries) are in the E7 report; this module is the
  procedure that produced them, small enough to read in one sitting.

  For each of the `n` runs of each arm - WITH the entry (`entries: [entry]`) and WITHOUT it
  (`entries: :none`) - it copies the mini-project's `seed/` into a NEW temporary root, builds
  the prompt with `Factory.Dispatch` and runs the builder ONCE through `Factory.Agents.Loop`
  with the configured provider (`Factory.Provider.configured/0`). Only then does it copy
  `hidden/` into the root (the agent never saw it) and run each criterion command there,
  recording pass/fail. Runs are sequential; the root is deleted at the end.

  A mini-project is a directory with `canary.json` (`title`, `goal`, `areas`, `visible`
  and `hidden` criteria as `{text, command}`), `seed/` and `hidden/`. The only one that ships
  is `priv/canaries/node-core`.

      mix factory.canary node-core --n 10

  Planner mode: a `canary.json` with `"role": "planner"` (no `seed/`, `hidden/` or criteria; the
  `goal` is the client's request and `plan_covers` lists words the plan must mention) runs the
  real planner per execution and scores the plan with deterministic checks, see
  `Factory.Canary.Planner`. It needs the database. `mix factory.canary <entry> --dir
  priv/canaries/planner-scheduling --n 3`.

  The score of a run is the fraction of criteria that passed; `summarize/1` averages it per arm
  and `Factory.Canary.Verdict.decide/2` turns the two arms into keep/retire. Tests use the
  fake provider and spend no quota.
  """

  alias Factory.Agents.Loop
  alias Factory.Agents.Tools, as: AgentTools
  alias Factory.Canary.Planner, as: PlannerArm
  alias Factory.Canary.QuotaWait
  alias Factory.Canary.Verdict
  alias Factory.Dispatch
  alias Factory.Projects.Project
  alias Factory.Queue.Worker
  alias Factory.RawFile
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Task
  alias Factory.Tools.CatalogEntry
  alias Factory.Tools.Command
  alias Factory.Tools.ReportResult

  @criterion_timeout :timer.seconds(120)

  @typedoc "One run: the outcome of the agent loop and `{criterion text, passed?}`."
  @type execution :: %{outcome: term(), criteria: [{String.t(), boolean()}]}

  @doc """
  Runs the canary: `n` executions of each arm. Options: `:dir` (mini-project, default
  `priv/canaries/node-core`), `:catalog` (catalog directory), `:provider`, `:needle` (fake
  provider script), `:max_turns` (default 40), `:model`.
  """
  @spec run(String.t(), pos_integer(), keyword()) :: map()
  def run(entry, n, opts \\ []) do
    opts = QuotaWait.with_budget(opts)
    spec = load(dir(entry, opts))
    _ = reset_failures(spec, opts)

    arms =
      Map.new([with: [entry], without: :none], fn {arm, entries} ->
        {arm, Enum.map(1..n, &execute(spec, entries, arm_opts(opts, arm, &1)))}
      end)

    summary = Map.new(arms, fn {arm, runs} -> {arm, summarize(runs)} end)

    %{
      entry: entry,
      n: n,
      runs: arms,
      arms: summary,
      verdict: Verdict.decide(summary.with, summary.without)
    }
  end

  @doc """
  Calibration mode: runs ONLY the WITHOUT arm (`entries: :none`) `n` times and reports, per
  criterion, how many runs passed it. A criterion every run passes (`passed == runs`) cannot tell
  the arms apart: `render_calibration/1` marks it `swap`. Same options as `run/3`; SPENDS
  quota (N builder runs).
  """
  @spec calibrate(String.t(), pos_integer(), keyword()) :: map()
  def calibrate(entry, n, opts \\ []) do
    opts = QuotaWait.with_budget(opts)
    spec = load(dir(entry, opts))
    _ = reset_failures(spec, opts)
    runs = Enum.map(1..n, &execute(spec, :none, arm_opts(opts, :without, &1)))
    summary = summarize(runs)
    %{entry: entry, n: n, runs: runs, criteria: summary.criteria, mean_score: summary.mean_score}
  end

  @doc "One line per criterion (`crit <text>: x/n -> swap|keep`), the mean score and the swap count."
  @spec render_calibration(map()) :: String.t()
  def render_calibration(%{entry: entry, n: n, criteria: criteria, mean_score: mean}) do
    rows =
      Enum.map(criteria, fn %{text: text, passed: passed, runs: runs} ->
        "crit #{text}: #{passed}/#{runs} -> #{if passed == runs, do: "swap", else: "keep"}"
      end)

    swaps = Enum.count(criteria, &(&1.passed == &1.runs))

    Enum.join(
      ["calibration: #{entry} (WITHOUT arm only, n=#{n})" | rows] ++
        [
          "mean score WITHOUT #{fmt(mean)}",
          "swap #{swaps} of #{length(criteria)} criteria (the arm without the entry already passes them all n times)"
        ],
      "
"
    )
  end

  @doc """
  The index canary (FAB-707.18): `n` runs of each arm of `arms`, a list of
  `{name, entries, index?}` or `{name, entries, index?, levers}` (entries injected, whether the
  `<catalog-index>` and the `catalog` tool are on, and the `Factory.Catalog.Levers` of the arm,
  FAB-707.23; the mini-project's optional "stack" feeds lever L3). Measures per run what the injection tradeoff turns on: did the agent
  call `catalog(id)`, the input tokens (input + cache write + cache read), the cache read, the
  estimated cost and the hidden-criteria score. Returns `%{arm_name => [run]}`; `index_summary/1`
  averages it. SPENDS quota like `run/3`.
  """
  @spec run_index([tuple()], pos_integer(), keyword()) :: map()
  def run_index(arms, n, opts \\ []) do
    opts = QuotaWait.with_budget(opts)
    spec = load(dir("node-core", opts))
    _ = reset_failures(spec, opts)

    Map.new(arms, fn arm ->
      {name, entries, index?, levers} = normalize_arm(arm)

      arm_opts =
        opts
        |> Keyword.put(:index, if(index?, do: :default, else: :none))
        |> Keyword.put(:levers, levers)

      {name, Enum.map(1..n, &execute(spec, entries, arm_opts(arm_opts, name, &1)))}
    end)
  end

  defp arm_opts(opts, arm, n), do: Keyword.merge(opts, arm: to_string(arm), run: n)

  defp normalize_arm({name, entries, index?}), do: {name, entries, index?, []}
  defp normalize_arm({_name, _entries, _index?, _levers} = arm), do: arm

  @doc "Averages the runs of one `run_index/3` arm."
  @spec index_summary([execution()]) :: map()
  def index_summary(runs) do
    %{
      runs: length(runs),
      catalog_calls: runs |> Enum.map(&length(&1.requested)) |> Enum.sum(),
      runs_that_asked: Enum.count(runs, &(&1.requested != [])),
      hints: runs |> Enum.map(&length(&1.hinted)) |> Enum.sum(),
      mean_input_tokens: mean(Enum.map(runs, & &1.input_tokens)),
      mean_cache_read: mean(Enum.map(runs, & &1.cache_read)),
      mean_cost_usd: mean(Enum.map(runs, & &1.cost_usd)),
      mean_score: mean(Enum.map(runs, &score/1))
    }
  end

  @doc "Reads and checks `canary.json` of a mini-project directory."
  @spec load(Path.t()) :: map()
  def load(dir) do
    spec = dir |> Path.join("canary.json") |> File.read!() |> Jason.decode!()
    Map.put(spec, "dir", dir)
  end

  @doc """
  Per arm: `mean_score` (average of each run's fraction of criteria passed) and, per criterion,
  `passed` of `runs`, in the order the criteria first appear.
  """
  @spec summarize([execution()]) :: Verdict.arm()
  def summarize(runs) do
    scores = Enum.map(runs, &score/1)

    criteria =
      runs
      |> Enum.flat_map(& &1.criteria)
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.map(fn {text, results} ->
        %{text: text, passed: Enum.count(results, & &1), runs: length(results)}
      end)

    %{mean_score: mean(scores), criteria: Enum.sort_by(criteria, & &1.text)}
  end

  @doc "The table `criterion | WITH x/n | WITHOUT y/n`, the mean scores and the verdict."
  @spec render(map()) :: String.t()
  def render(%{entry: entry, n: n, arms: arms, verdict: {kind, reason}}) do
    rows =
      Enum.map(arms.with.criteria, fn %{text: text, passed: passed} ->
        without = Enum.find(arms.without.criteria, &(&1.text == text))
        "#{text} | WITH #{passed}/#{n} | WITHOUT #{(without && without.passed) || 0}/#{n}"
      end)

    Enum.join(
      ["canary: #{entry} (n=#{n} per arm)" | rows] ++
        [
          "mean score | WITH #{fmt(arms.with.mean_score)} | WITHOUT #{fmt(arms.without.mean_score)}",
          "verdict: #{kind} - #{reason}"
        ],
      "\n"
    )
  end

  defp score(%{criteria: []}), do: 0.0
  defp score(%{criteria: criteria}), do: Enum.count(criteria, &elem(&1, 1)) / length(criteria)

  defp mean([]), do: 0.0
  defp mean(scores), do: Enum.sum(scores) / length(scores)

  defp fmt(score), do: :erlang.float_to_binary(score * 1.0, decimals: 2)

  defp dir(entry, opts), do: Keyword.get_lazy(opts, :dir, fn -> default_dir(entry) end)

  @doc """
  The mini-project used when `--dir` is not given: `priv/canaries/<entry>` if it exists (an entry
  with its own canary is measured on it), else the generic `node-core` (FAB-707.17).
  """
  @spec default_dir(String.t()) :: Path.t()
  def default_dir(entry) do
    own = Application.app_dir(:factory, Path.join("priv/canaries", entry))

    if File.dir?(own),
      do: own,
      else: Application.app_dir(:factory, "priv/canaries/node-core")
  end

  # An execution that hits the quota wall does not count: it waits and repeats (FAB-707.24).
  defp execute(spec, entries, opts) do
    QuotaWait.run(opts, fn -> execute_once(spec, entries, opts) end)
  end

  # `"role": "planner"` scores the generated plan (Factory.Canary.Planner); absent = builder.
  defp execute_once(%{"role" => "planner"} = spec, entries, opts),
    do: PlannerArm.execute(spec, entries, opts)

  # One execution in its own fresh root.
  defp execute_once(spec, entries, opts) do
    root = Path.join(System.tmp_dir!(), "canary-#{System.unique_integer([:positive])}")

    try do
      _ = File.cp_r!(Path.join(spec["dir"], "seed"), root)
      {summary, requested, hinted} = build(spec, root, entries, opts)
      _ = File.cp_r!(Path.join(spec["dir"], "hidden"), root)

      criteria =
        for c <- spec["visible"] ++ spec["hidden"],
            do: {c["text"], passes?(root, c, spec, opts)}

      if opts[:keep], do: keep_tree(root, spec, opts)

      %{
        outcome: summary.outcome,
        criteria: criteria,
        requested: requested,
        hinted: hinted,
        input_tokens:
          Enum.sum(
            Enum.map(
              summary.usages,
              &(&1.input_tokens + &1.cache_write_tokens + &1.cache_read_tokens)
            )
          ),
        cache_read: Enum.sum(Enum.map(summary.usages, & &1.cache_read_tokens)),
        cost_usd: summary.spent_usd
      }
    after
      File.rm_rf(root)
    end
  end

  defp build(spec, root, entries, opts) do
    levers = Keyword.get(opts, :levers, [])
    stack = Map.get(spec, "stack", [])

    task = %Task{
      code: "CANARY",
      title: spec["title"],
      goal: spec["goal"],
      context: "",
      project: %Project{path: root, stack: stack},
      specialist: nil,
      areas: Enum.map(spec["areas"], &%Area{path: &1}),
      criteria:
        spec["visible"]
        |> Enum.with_index(1)
        |> Enum.map(fn {c, i} -> %Criterion{id: i, text: c["text"], command: c["command"]} end)
    }

    dispatch_opts = [
      entries: entries,
      memory: false,
      profile: :none,
      gap: :none,
      index: Keyword.get(opts, :index, :none),
      levers: levers,
      directory: Keyword.get(opts, :catalog, "priv/specialists")
    ]

    {:ok, prefix} =
      Dispatch.build(
        task,
        :builder,
        Worker.doctrine_for(task, :builder, levers: levers),
        dispatch_opts
      )

    {:ok, collector} = ReportResult.start_collector()
    {:ok, log} = CatalogEntry.start_log()

    {:ok, tools} =
      AgentTools.build("builder", root, task.areas, collector,
        catalog_log: log,
        levers: levers,
        hints: %{injected: if(is_list(entries), do: entries, else: []), stack: stack},
        directory: Keyword.get(opts, :catalog, "priv/specialists")
      )

    # Without the index the agent is not told the tool exists: it is not offered either.
    tools = if dispatch_opts[:index] == :none, do: Map.delete(tools, "catalog"), else: tools

    {:ok, summary} =
      Loop.run(
        [
          root: root,
          model: Keyword.get(opts, :model, "sonnet-5"),
          role: "builder",
          messages: [%{role: :user, content: prefix.text}],
          max_turns: Keyword.get(opts, :max_turns, 40),
          tools: tools,
          quota: nil
        ] ++ Keyword.take(opts, [:provider, :needle])
      )

    requested = CatalogEntry.requested(log)
    hinted = CatalogEntry.hinted(log)
    CatalogEntry.stop_log(log)

    case summary do
      %{outcome: :error, error_reason: {:quota, reopens_at}} -> QuotaWait.wall!(reopens_at)
      _ -> {summary, requested, hinted}
    end
  end

  defp passes?(root, %{"command" => command} = criterion, spec, opts) do
    result = Command.run_split_streams(root, command, timeout: @criterion_timeout)

    if match?({:ok, %{code: 0}}, result) do
      true
    else
      _ = record_failure(spec, opts, criterion, result)
      false
    end
  end

  @output_cap 2048

  # FAB-707.17: WHY a check failed. Each failing criterion appends a block to
  # `<dir>/canary-fail-<id>-<arm>.txt` (`:invalid_dir`, default the tmp dir, the same as the
  # planner's `canary-invalid-*`): run number, criterion text, command, exit code and
  # stdout + stderr cut to ~2 KB. Without it only the count survives and a wrong sensor cannot be
  # told from a bad input.
  defp record_failure(spec, opts, criterion, result) do
    dir = Keyword.get(opts, :invalid_dir, System.tmp_dir!())
    _ = File.mkdir_p(dir)

    {code, output} =
      case result do
        {:ok, r} -> {r.code, r.stdout <> r.stderr}
        other -> {"error", inspect(other)}
      end

    output =
      if byte_size(output) > @output_cap,
        do: binary_part(output, 0, @output_cap) <> "
...[cut]",
        else: output

    block =
      "=== run #{opts[:run]} ===
criterion: #{criterion["text"]}
command: #{criterion["command"]}
" <>
        "exit code: #{code}
--- output ---
#{String.trim_trailing(output)}

"

    _ = File.write(fail_path(spec, opts), block, [:append])
  end

  @doc false
  # The `--keep` directory of one run (`<dir>/canary-keep/<id>/<arm>-<n>/`), shared with the planner arm.
  def keep_path(spec, opts) do
    id = spec["dir"] |> to_string() |> Path.basename()
    dir = Keyword.get(opts, :invalid_dir, System.tmp_dir!())
    Path.join([dir, "canary-keep", id, "#{opts[:arm] || "run"}-#{opts[:run]}"])
  end

  @doc false
  # Appends the block of a failed check of the planner arm, in the format of the builder's.
  def record_check_failure(spec, opts, text, command, detail) do
    dir = Keyword.get(opts, :invalid_dir, System.tmp_dir!())
    _ = File.mkdir_p(dir)

    block =
      "=== run #{opts[:run]} ===
criterion: #{text}
command: #{command}
" <>
        "exit code: 1
--- output ---
#{String.trim_trailing(detail)}

"

    File.write(fail_path(spec, opts), block, [:append])
  end

  defp fail_path(spec, opts) do
    id = spec["dir"] |> to_string() |> Path.basename()
    dir = Keyword.get(opts, :invalid_dir, System.tmp_dir!())
    Path.join(dir, "canary-fail-#{id}-#{opts[:arm] || "run"}.txt")
  end

  # Start of each command: the failure files of this mini-project begin empty.
  defp reset_failures(spec, opts) do
    id = spec["dir"] |> to_string() |> Path.basename()
    dir = Keyword.get(opts, :invalid_dir, System.tmp_dir!())
    prefix = "canary-fail-#{id}-"

    # not Path.wildcard: a Windows tmp dir has backslashes, which a glob reads as escapes
    for f <- ls_or_empty(dir),
        String.starts_with?(f, prefix),
        do: File.rm(Path.join(dir, f))
  end

  defp ls_or_empty(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _} -> []
    end
  end

  @skipped ~w(node_modules _build deps .git)

  # Own walk (not `File.cp_r`) so the heavy directories are never copied at all. Raw
  # (FAB-503.5): a kept tree is a few hundred calls that, through `file_server_2`, waited 60 s
  # in its queue under the suite.
  #
  # Public (but `@doc false`) only so its file_server calls can be counted.
  @doc false
  @spec copy_tree(Path.t(), Path.t()) :: :ok
  def copy_tree(from, to) do
    RawFile.mkdir_p!(to)

    for name <- RawFile.ls!(from), name not in @skipped do
      src = Path.join(from, name)
      dst = Path.join(to, name)
      if File.dir?(src, [:raw]), do: copy_tree(src, dst), else: RawFile.cp!(src, dst)
    end

    :ok
  end

  # `--keep`: the final tree of the run, at `<dir>/canary-keep/<id>/<arm>-<n>/`.
  defp keep_tree(root, spec, opts) do
    dest = keep_path(spec, opts)
    _ = File.rm_rf(dest)
    copy_tree(root, dest)
    IO.puts("canary: run tree kept at #{dest}")
  end
end
