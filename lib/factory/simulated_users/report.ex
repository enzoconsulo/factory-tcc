defmodule Factory.SimulatedUsers.Report do
  @moduledoc """
  The report of the simulated users (FAB-705.4): evidence, never a gate. `summarize/1` turns
  the sessions (`Factory.SimulatedUsers.Session.Result`) into numbers per task; `render/2`
  writes the markdown, which ALWAYS ends with the fixed limits block (`limits/0`).

  Per task: success rate (personas that succeeded ÷ personas that ran it), steps ÷ ideal per
  persona and on average, and the stuck points (persona, screen, element, last thought).

  A task stopped by the infrastructure, not by the product (`:token_cap`, `:provider_error`,
  `:unreadable`, `{:browser, _}`), did not run to an outcome: it is left out of the rate and
  of the corrective rule and listed as a note (`summary.excluded`).

  Pure: no file, no database, no model.
  """

  alias Factory.SimulatedUsers.Session.Result

  @limits """
  ## Limits of simulated users (fixed text)
  1. AI personas are more homogeneous and more efficient than people; they underestimate human friction (distraction, hurry, misreading).
  2. They find friction and rank variants; they do NOT estimate demand, price or conversion.
  3. They are never the only gate: a bad score becomes a corrective task; a good score does not prove the product sells.
  4. Profiles are NOT calibrated with real data unless stated above.
  5. Small N: with 40 sessions, a difference below ~20 percentage points between variants is noise.
  6. Accessibility through the accessibility tree does not replace a real screen reader.
  """

  @infrastructure [:token_cap, :provider_error, :unreadable]

  @type row :: %{
          task_id: term(),
          persona_id: String.t(),
          accessibility: atom(),
          success?: boolean(),
          steps: non_neg_integer(),
          ideal_steps: non_neg_integer() | nil,
          ratio: float() | nil,
          stop: atom() | tuple(),
          stuck: map() | nil
        }

  @type task :: %{
          id: term(),
          ran: pos_integer(),
          succeeded: non_neg_integer(),
          success_rate: float(),
          mean_ratio: float() | nil,
          personas: [row()],
          stuck: [map()]
        }

  @type t :: %{
          tasks: [task()],
          excluded: [row()],
          interview: [%{persona_id: String.t(), question: String.t(), answer: String.t()}],
          usage: %{input: non_neg_integer(), output: non_neg_integer()}
        }

  @doc "The fixed limits block, the last thing of every report."
  @spec limits() :: String.t()
  def limits, do: @limits

  @doc "The numbers per task of `results`, tasks in the order they first appear."
  @spec summarize([Result.t()]) :: t()
  def summarize(results) do
    rows = for %Result{} = result <- results, task <- result.tasks, do: row(result, task)
    {counted, excluded} = Enum.split_with(rows, &counted?/1)

    tasks =
      counted
      |> Enum.map(& &1.task_id)
      |> Enum.uniq()
      |> Enum.map(fn id -> task(id, Enum.filter(counted, &(&1.task_id == id))) end)

    %{tasks: tasks, excluded: excluded, interview: interview(results), usage: usage(results)}
  end

  defp row(%Result{persona: persona}, task) do
    ideal = Map.get(task, :ideal_steps)

    %{
      task_id: task.id,
      persona_id: persona.profile.id,
      accessibility: persona.profile.accessibility,
      success?: task.success?,
      steps: task.steps,
      ideal_steps: ideal,
      ratio: if(is_integer(ideal) and ideal > 0, do: task.steps / ideal),
      stop: task.stop,
      stuck: task.stuck
    }
  end

  defp counted?(%{stop: {:browser, _reason}}), do: false
  defp counted?(%{stop: stop}), do: stop not in @infrastructure

  defp task(id, rows) do
    succeeded = Enum.count(rows, & &1.success?)

    %{
      id: id,
      ran: length(rows),
      succeeded: succeeded,
      success_rate: succeeded / length(rows),
      mean_ratio: mean(for %{ratio: r} <- rows, r != nil, do: r),
      personas: rows,
      stuck:
        for %{success?: false} = r <- rows do
          stuck = r.stuck || %{}

          %{
            persona_id: r.persona_id,
            screen: stuck[:screen],
            element: stuck[:element],
            last_thought: stuck[:last_thought]
          }
        end
    }
  end

  defp mean([]), do: nil
  defp mean(values), do: Enum.sum(values) / length(values)

  defp interview(results) do
    for %Result{persona: persona, interview: entries} <- results, entry <- entries do
      %{persona_id: persona.profile.id, question: entry.question, answer: entry.answer}
    end
  end

  # The usability layer pays the persona build and the session.
  defp usage(results) do
    Enum.reduce(results, %{input: 0, output: 0}, fn %Result{} = r, acc ->
      build = (r.persona && r.persona.usage) || %{input: 0, output: 0}

      %{
        input: acc.input + r.usage.input + build.input,
        output: acc.output + r.usage.output + build.output
      }
    end)
  end

  @doc """
  The markdown report. `meta` (all optional): `:seed`, `:models` (`name => version`),
  `:usage` (`layer => %{input, output}`; the usability layer defaults to the summary's),
  `:scale` (the funnel of `Factory.SimulatedUsers.Scale.funnel/2`), `:ab` (the map of
  `Factory.SimulatedUsers.Ab.compare/2`), `:rules` (`Factory.SimulatedUsers.Rules.decide/1`)
  and `:calibrated?` (default `false`).

  Sections, in this order: tasks, funnel (with `:scale`), A/B (with `:ab`), seed and models,
  token cost, corrections and notes, `Graus de prova:`, the calibration line and the fixed
  limits block.
  """
  @spec render(t(), map()) :: String.t()
  def render(summary, meta \\ %{}) do
    [
      "# Simulated users\n",
      tasks_section(summary),
      meta[:scale] && funnel_section(meta.scale),
      meta[:ab] && ab_section(meta.ab),
      models_section(meta),
      cost_section(summary, meta),
      notes_section(summary, meta[:rules]),
      "Graus de prova: [executed] task success, steps ÷ ideal and funnel (measured by the " <>
        "loop) · [judged] intent (SSR) and interview\n",
      "Calibrated with real data: #{if meta[:calibrated?], do: "yes", else: "no"}\n",
      @limits
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join("\n")
  end

  # --- sections -------------------------------------------------------------------------

  defp tasks_section(summary) do
    rows =
      Enum.flat_map(summary.tasks, fn t ->
        personas =
          Enum.map(t.personas, fn r ->
            line([t.id, r.persona_id, yes_no(r.success?), ratio(r), stuck_cell(r)])
          end)

        total =
          line([
            t.id,
            "**all**",
            "**#{t.succeeded}/#{t.ran}**",
            "**mean #{number(t.mean_ratio)}**",
            "#{length(t.stuck)} stuck"
          ])

        personas ++ [total]
      end)

    [
      "## Tasks\n\n",
      if(rows == [],
        do: "No task ran.\n",
        else:
          Enum.join(
            [
              line(["Task", "Persona", "Success", "Steps ÷ ideal", "Stuck at"]),
              "|---|---|---|---|---|"
            ] ++
              rows,
            "\n"
          ) <> "\n"
      ),
      stuck_details(summary.tasks),
      interview_section(summary.interview)
    ]
    |> IO.iodata_to_binary()
  end

  defp ratio(%{ratio: nil, steps: steps}), do: "— (#{steps} steps, no ideal)"
  defp ratio(r), do: "#{number(r.ratio)} (#{r.steps} ÷ #{r.ideal_steps})"

  defp stuck_cell(%{success?: true}), do: "—"
  defp stuck_cell(%{stuck: nil}), do: "no stuck point recorded"

  defp stuck_cell(%{stuck: stuck}) do
    element = if stuck[:element], do: ~s(element "#{stuck[:element]}"), else: "no element"
    if stuck[:last_thought], do: ~s(#{element} — "#{stuck[:last_thought]}"), else: element
  end

  defp stuck_details(tasks) do
    case for t <- tasks, s <- t.stuck, do: {t.id, s} do
      [] ->
        ""

      points ->
        details =
          Enum.map(points, fn {id, s} ->
            "- #{id} · #{s.persona_id} · element #{inspect(s.element)} · last thought " <>
              "#{inspect(s.last_thought)}\n\n```text\n#{s.screen || "(no screen)"}\n```\n"
          end)

        IO.iodata_to_binary(["\n### Stuck points\n\n", Enum.intersperse(details, "\n")])
    end
  end

  defp interview_section([]), do: ""

  defp interview_section(entries) do
    lines = Enum.map(entries, &"- #{&1.persona_id} · #{flat(&1.question)} → #{flat(&1.answer)}\n")
    IO.iodata_to_binary(["\n### Interview\n\n" | lines])
  end

  defp funnel_section(funnel) do
    rows =
      for v <- funnel, s <- v.stages do
        line([v.variant, s.stage, s.reached, s.continued])
      end

    totals =
      Enum.map(funnel, fn v ->
        "- Variant #{v.variant}: #{v.completed}/#{v.sessions} completed; mean intent (SSR) " <>
          "#{number(v.intent_mean)}\n"
      end)

    IO.iodata_to_binary([
      "## Funnel by stage\n\n",
      Enum.join(
        [line(["Variant", "Stage", "Reached", "Continued"]), "|---|---|---|---|"] ++ rows,
        "\n"
      ),
      "\n\n",
      totals
    ])
  end

  defp ab_section(ab) do
    rows =
      for {model, m} <- ab.per_model do
        {lo, hi} = m.ci

        line([
          model,
          number(m.diff),
          "[#{number(lo)}, #{number(hi)}]",
          number(Map.get(m, :accessibility_diff)),
          m.verdict
        ])
      end

    IO.iodata_to_binary([
      "## A/B\n\n",
      "Decision: #{decision(ab)}\n\n",
      Enum.join(
        [
          line(["Model", "A − B", "95% interval", "A − B (accessibility)", "Verdict"]),
          "|---|---|---|---|---|"
        ] ++
          rows,
        "\n"
      ),
      "\n"
    ])
  end

  defp decision(ab) do
    base =
      case ab.decision do
        {:leaning, v} -> "leaning #{v}"
        v -> to_string(v)
      end

    flags =
      [
        ab.actionable? && "actionable: take it to a test with real people",
        !ab.actionable? && "not actionable",
        ab.disagreement? && "the models disagree",
        Map.get(ab, :accessibility_against?) && "the accessibility group is worse with it"
      ]
      |> Enum.filter(&is_binary/1)

    Enum.join([base | flags], "; ")
  end

  defp models_section(meta) do
    models =
      meta
      |> Map.get(:models, %{})
      |> Enum.map(fn {name, version} -> "- #{name}: #{versions(version)}\n" end)

    IO.iodata_to_binary([
      "## Seed and models\n\n",
      "- Seed: #{seed(Map.get(meta, :seed))}\n",
      if(models == [], do: "- Models: not recorded\n", else: models)
    ])
  end

  defp seed(nil), do: "not recorded"
  defp seed(seed) when is_integer(seed) or is_binary(seed), do: to_string(seed)
  defp seed(seed), do: inspect(seed)

  defp versions(list) when is_list(list), do: Enum.join(list, ", ")
  defp versions(version), do: to_string(version)

  defp cost_section(summary, meta) do
    layers = Map.merge(%{usability: summary.usage}, Map.get(meta, :usage, %{}))
    rows = for {layer, u} <- layers, do: line([layer, u.input, u.output])

    IO.iodata_to_binary([
      "## Token cost\n\n",
      Enum.join([line(["Layer", "Input", "Output"]), "|---|---|---|"] ++ rows, "\n"),
      "\n"
    ])
  end

  defp notes_section(summary, rules) do
    rules = rules || %{correctives: [], notes: []}

    lines =
      Enum.map(rules.correctives, &"- corrective (#{&1.reason}): #{point(&1)}\n") ++
        Enum.map(rules.notes, &"- note (#{&1.reason}): #{point(&1)}\n") ++
        Enum.map(
          summary.excluded,
          &"- not counted: #{&1.task_id} · #{&1.persona_id} (#{stop(&1.stop)})\n"
        )

    IO.iodata_to_binary([
      "## Corrections and notes\n\n",
      if(lines == [], do: "- none\n", else: lines)
    ])
  end

  defp point(p) do
    element = if p.element, do: ~s(element "#{p.element}"), else: "the whole task"
    "#{p.task_id} · #{element} · personas #{Enum.join(p.personas, ", ")}"
  end

  defp stop({:browser, reason}), do: "browser: #{inspect(reason)}"
  defp stop(stop), do: to_string(stop)

  # --- cells ----------------------------------------------------------------------------

  defp line(cells), do: "| " <> Enum.map_join(cells, " | ", &cell/1) <> " |"

  defp cell(value) when is_binary(value), do: value |> flat() |> String.replace("|", "\\|")
  defp cell(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp cell(value), do: inspect(value)

  defp flat(text), do: text |> to_string() |> String.replace(~r/\s*\n\s*/, " ")

  defp yes_no(true), do: "yes"
  defp yes_no(false), do: "no"

  defp number(nil), do: "—"
  defp number(value) when is_integer(value), do: Integer.to_string(value)
  defp number(value), do: value |> Float.round(2) |> Float.to_string()
end
