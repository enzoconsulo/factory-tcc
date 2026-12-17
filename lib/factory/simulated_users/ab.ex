defmodule Factory.SimulatedUsers.Ab do
  @moduledoc """
  Ranking two variants with the scale layer (FAB-705.4, layer b). Input: per model, the
  results of `Factory.SimulatedUsers.Scale.run/3` for variant A and for variant B, the SAME
  profile seeds in both (a matched pair per `profile_id`).

  Metric: the share that completed the funnel. Per model, the difference A − B with a 95%
  interval by PAIRED bootstrap (resamples the pairs; `:resamples` 2000, explicit `:seed`),
  and a verdict: `:tie` when `|diff| < 0.20` or the interval contains 0, else `:a`/`:b`.

  Decision:

    * winner `v` only when EVERY model says `v`, there are 2 or more models, and the
      difference inside the accessibility group (`accessibility != :none`) is not against
      `v` in any model (`accessibility_against?: true` otherwise, decision `:tie`);
    * a single model → `{:leaning, v}`, `actionable?: false`;
    * models that disagree → `:tie` with `disagreement?: true`.

  Determinism uses explicit `:rand` state, re-seeded per model, so the interval of a model
  does not depend on the others.
  """

  @algorithm :exsss
  @resamples 2000
  @tie_below 0.20

  @type verdict :: :a | :b | :tie
  @type measure :: %{
          diff: float(),
          ci: {float(), float()},
          verdict: verdict(),
          accessibility_diff: float() | nil,
          pairs: pos_integer()
        }

  @type t :: %{
          decision: :a | :b | :tie | {:leaning, :a | :b},
          actionable?: boolean(),
          disagreement?: boolean(),
          accessibility_against?: boolean(),
          per_model: %{term() => measure()}
        }

  @doc """
  Compares the variants per model. `opts`: `:seed` (required), `:resamples` (#{@resamples}).
  Lists that do not match one to one by `profile_id` → `{:error, :unpaired}`.
  """
  @spec compare(%{term() => {[map()], [map()]}}, keyword()) ::
          {:ok, t()} | {:error, :unpaired | :no_models}
  def compare(by_model, opts) when map_size(by_model) == 0 and is_list(opts),
    do: {:error, :no_models}

  def compare(by_model, opts) do
    seed = Keyword.fetch!(opts, :seed)
    resamples = Keyword.get(opts, :resamples, @resamples)

    with {:ok, paired} <- pair_all(by_model) do
      per_model =
        Map.new(paired, fn {model, pairs} -> {model, measure(pairs, seed, resamples)} end)

      {:ok, Map.put(decide(per_model), :per_model, per_model)}
    end
  end

  defp pair_all(by_model) do
    Enum.reduce_while(by_model, {:ok, []}, fn {model, {a, b}}, {:ok, acc} ->
      case pair(a, b) do
        {:ok, pairs} -> {:cont, {:ok, [{model, pairs} | acc]}}
        :error -> {:halt, {:error, :unpaired}}
      end
    end)
  end

  # {a_completed (0/1), b_completed (0/1), accessible?}, sorted by profile.
  defp pair(a, b) do
    by_a = Map.new(a, &{&1.profile_id, &1})
    by_b = Map.new(b, &{&1.profile_id, &1})

    if a != [] and map_size(by_a) == length(a) and map_size(by_b) == length(b) and
         Enum.sort(Map.keys(by_a)) == Enum.sort(Map.keys(by_b)) do
      {:ok,
       for id <- Enum.sort(Map.keys(by_a)) do
         ra = Map.fetch!(by_a, id)
         {done(ra), done(Map.fetch!(by_b, id)), Map.get(ra, :accessibility, :none) != :none}
       end}
    else
      :error
    end
  end

  defp done(%{completed?: true}), do: 1
  defp done(_result), do: 0

  defp measure(pairs, seed, resamples) do
    diffs = Enum.map(pairs, fn {a, b, _access} -> a - b end)
    diff = mean(diffs)
    ci = bootstrap(List.to_tuple(diffs), seed, resamples)
    access = for {a, b, true} <- pairs, do: a - b

    %{
      diff: diff,
      ci: ci,
      verdict: verdict(diff, ci),
      accessibility_diff: if(access == [], do: nil, else: mean(access)),
      pairs: length(pairs)
    }
  end

  defp mean(values), do: Enum.sum(values) / length(values)

  # Resamples the pairs with replacement; the 2.5% and 97.5% percentiles of the mean diff.
  defp bootstrap(diffs, seed, resamples) do
    n = tuple_size(diffs)

    {means, _state} =
      Enum.map_reduce(1..resamples, :rand.seed_s(@algorithm, seed), fn _r, state ->
        {sum, state} =
          Enum.reduce(1..n, {0, state}, fn _i, {sum, st} ->
            {k, st} = :rand.uniform_s(n, st)
            {sum + elem(diffs, k - 1), st}
          end)

        {sum / n, state}
      end)

    sorted = means |> Enum.sort() |> List.to_tuple()
    {percentile(sorted, 0.025), percentile(sorted, 0.975)}
  end

  defp percentile(sorted, q), do: elem(sorted, round(q * (tuple_size(sorted) - 1)))

  defp verdict(diff, {lo, hi}) do
    cond do
      abs(diff) < @tie_below or (lo <= 0 and hi >= 0) -> :tie
      diff > 0 -> :a
      true -> :b
    end
  end

  defp decide(per_model) do
    measures = Map.values(per_model)
    verdicts = measures |> Enum.map(& &1.verdict) |> Enum.uniq()

    case verdicts do
      [v] when v != :tie -> winner(v, measures)
      [:tie] -> outcome(:tie, false, false, false)
      _disagree -> outcome(:tie, false, true, false)
    end
  end

  defp winner(v, measures) do
    cond do
      Enum.any?(measures, &against?(&1.accessibility_diff, v)) ->
        outcome(:tie, false, false, true)

      length(measures) < 2 ->
        outcome({:leaning, v}, false, false, false)

      true ->
        outcome(v, true, false, false)
    end
  end

  defp against?(nil, _v), do: false
  defp against?(diff, :a), do: diff < 0
  defp against?(diff, :b), do: diff > 0

  defp outcome(decision, actionable?, disagreement?, against?) do
    %{
      decision: decision,
      actionable?: actionable?,
      disagreement?: disagreement?,
      accessibility_against?: against?
    }
  end
end
