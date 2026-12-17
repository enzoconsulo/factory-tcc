defmodule Mix.Tasks.Factory.Canary do
  @shortdoc "A/B canary: measures one catalog entry against hidden criteria"

  @moduledoc """
  Runs the lean A/B canary of `Factory.Canary` on the configured provider (this SPENDS quota:
  2 x N builder runs).

      mix factory.canary node-core --n 10

  `--dir <mini-project>` picks another canary (`priv/canaries/planner-scheduling` measures a
  `role-planner` entry on the generated plan; needs the database). The first argument is the
  catalog entry id. `--calibrate` runs only the arm WITHOUT the entry and prints, per criterion,
  how many of the n runs passed it (`crit X: 3/3 -> swap`): a criterion the model already passes
  every time measures nothing and must be replaced (FAB-707.17). `--set` (FAB-707.34) measures
  the entry beside the neighbours the real selection gives the seed's areas (arm SET) against
  the entry alone (arm ALONE) and prints the line `set: <ids>`; it refuses, before any run, a
  seed whose selection lacks the entry or holds only it, a planner seed, and `--calibrate` or
  `--index` alongside it. Prints the table per criterion, the mean score of
  each arm and the verdict. The measured result for the 7 catalog entries (n=10 per arm) is in
  the E7 report. The rules live in `Factory.Canary`; this task is only the shell.
  """

  use Mix.Task

  alias Factory.Canary
  alias Factory.Catalog

  @passed [:dir, :keep, :max_waits, :max_wait_ms]

  @impl Mix.Task
  def run(args) do
    {opts, rest} =
      OptionParser.parse!(args,
        strict: [
          n: :integer,
          index: :boolean,
          arms: :string,
          dir: :string,
          calibrate: :boolean,
          set: :boolean,
          keep: :boolean,
          max_waits: :integer,
          max_wait_hours: :integer
        ]
      )

    opts = wait_limit(opts)
    set_alone!(opts)

    n = Keyword.get(opts, :n, 1)

    entry =
      case rest do
        [id] -> id
        _ -> Mix.raise("usage: mix factory.canary <entry> --n N")
      end

    if Catalog.get(entry) == nil, do: Mix.raise("no catalog entry named #{entry}")
    if n < 1, do: Mix.raise("--n must be at least 1")

    Factory.Quiet.start!()

    cond do
      Keyword.get(opts, :calibrate, false) ->
        Mix.shell().info(
          Canary.render_calibration(
            measured!(Canary.calibrate(entry, n, Keyword.take(opts, @passed)))
          )
        )

      Keyword.get(opts, :index, false) ->
        Mix.shell().info(render_index(entry, n, Keyword.get(opts, :arms), opts))

      Keyword.get(opts, :set, false) ->
        Mix.shell().info(render_set(entry, n, opts))

      true ->
        Mix.shell().info(
          Canary.render(measured!(Canary.run(entry, n, Keyword.take(opts, @passed))))
        )
    end
  end

  # FAB-707.17: a run whose agent never answered stops the canary with no verdict.
  defp measured!({:error, sentence}), do: Mix.raise(sentence)
  defp measured!(report), do: report

  # The sentence of `Canary.run_set/3` (a refusal before any run, or a run with no answer) stops
  # the command with no verdict.
  defp render_set(entry, n, opts) do
    case Canary.run_set(entry, n, Keyword.take(opts, @passed)) do
      {:ok, report} -> Canary.render_set(report)
      {:error, sentence} -> Mix.raise(sentence)
    end
  end

  # FAB-707.34: `--set` is its own pair of arms; with another mode it would measure neither.
  defp set_alone!(opts) do
    if Keyword.get(opts, :set, false) and
         (Keyword.get(opts, :calibrate, false) or Keyword.get(opts, :index, false)),
       do: Mix.raise("--set cannot be combined with --calibrate or --index: run them apart")
  end

  defp wait_limit(opts) do
    case Keyword.pop(opts, :max_wait_hours) do
      {nil, rest} -> rest
      {hours, rest} -> Keyword.put(rest, :max_wait_ms, :timer.hours(hours))
    end
  end

  # FAB-707.18: the arms are the index tradeoff, not the entry's value.
  #   index          the entry is injected AND the index + `catalog` tool are on (new design)
  #   no_index       the entry is injected, no index, no tool (what ran before)
  #   index_only     nothing injected; the index and the tool are all the agent has
  defp render_index(entry, n, only, opts) do
    arms = [
      {:index, [entry], true},
      {:no_index, [entry], false},
      {:index_only, :none, true},
      # FAB-707.23: the three levers, measured apart and together
      {:l12, :none, true, [:l1, :l2]},
      {:l3, :none, true, [:l3]},
      {:l123, :none, true, [:l1, :l2, :l3]},
      {:injected_l123, [entry], true, [:l1, :l2, :l3]}
    ]

    wanted =
      if only, do: String.split(only, ","), else: Enum.map(arms, &Atom.to_string(elem(&1, 0)))

    arms
    |> Enum.filter(fn arm -> Atom.to_string(elem(arm, 0)) in wanted end)
    |> Canary.run_index(n, Keyword.take(opts, @passed -- [:dir]))
    |> measured!()
    |> Enum.sort_by(fn {name, _} -> name end)
    |> Enum.map_join("\n", fn {name, runs} ->
      s = Canary.index_summary(runs)

      "#{name}: runs=#{s.runs} asked=#{s.runs_that_asked} catalog_calls=#{s.catalog_calls} hints=#{s.hints} " <>
        "input_tokens=#{round(s.mean_input_tokens)} cache_read=#{round(s.mean_cache_read)} " <>
        "score=#{Float.round(s.mean_score, 2)} cost_usd=#{Float.round(s.mean_cost_usd, 3)}"
    end)
  end
end
