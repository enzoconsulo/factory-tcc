defmodule Factory.SimulatedUsers.ReportTest do
  @moduledoc """
  The report of the simulated users (FAB-705.4): the task table measured by the loop, the
  proof levels and, at the end, the fixed limits block, compared with the constant AND with
  the literal text of the card (copied here), so a changed letter breaks the test.
  """

  use ExUnit.Case, async: true

  alias Factory.SimulatedUsers.Persona
  alias Factory.SimulatedUsers.Profile
  alias Factory.SimulatedUsers.Report
  alias Factory.SimulatedUsers.Session.Result

  @limits_literal """
  ## Limits of simulated users (fixed text)
  1. AI personas are more homogeneous and more efficient than people; they underestimate human friction (distraction, hurry, misreading).
  2. They find friction and rank variants; they do NOT estimate demand, price or conversion.
  3. They are never the only gate: a bad score becomes a corrective task; a good score does not prove the product sells.
  4. Profiles are NOT calibrated with real data unless stated above.
  5. Small N: with 40 sessions, a difference below ~20 percentage points between variants is noise.
  6. Accessibility through the accessibility tree does not replace a real screen reader.
  """

  @stuck %{
    screen: ~s(textbox "E-mail"\nbutton "Continuar"),
    element: "Continuar",
    last_thought: "não sei"
  }

  defp result(id, tasks, usage \\ %{input: 100, output: 10}) do
    profile = %Profile{id: id, accessibility: :none}

    %Result{
      persona: %Persona{profile: profile, narrative: "n", usage: %{input: 5, output: 1}},
      tasks: tasks,
      usage: usage
    }
  end

  defp task(success?, steps, stop, stuck \\ nil) do
    %{id: "t1", success?: success?, steps: steps, ideal_steps: 4, stop: stop, stuck: stuck}
  end

  defp three_personas do
    [
      result("u01", [task(true, 4, :satisfied)]),
      result("u02", [task(true, 8, :satisfied)]),
      result("u03", [task(false, 6, :gave_up, @stuck)])
    ]
  end

  @ab %{
    decision: :a,
    actionable?: true,
    disagreement?: false,
    per_model: %{"haiku-4.5" => %{diff: 0.4, ci: {0.25, 0.55}, verdict: :a}}
  }

  test "limits/0 is the literal fixed text of the card" do
    assert Report.limits() == @limits_literal
  end

  test "render/2 carries the limits block byte by byte, last, with and without A/B" do
    summary = Report.summarize(three_personas())

    for meta <- [%{seed: 42}, %{seed: 42, ab: @ab}] do
      markdown = Report.render(summary, meta)
      assert String.contains?(markdown, Report.limits())
      assert String.contains?(markdown, @limits_literal)
      assert String.ends_with?(markdown, @limits_literal)
    end

    assert Report.render(summary, %{seed: 42, ab: @ab}) =~ "## A/B"
    refute Report.render(summary, %{seed: 42}) =~ "## A/B"
  end

  test "3 scripted personas: success 2/3, ratios 1.0 and 2.0, the stuck point and the proof levels" do
    summary = Report.summarize(three_personas())

    assert [%{id: "t1", ran: 3, succeeded: 2} = t1] = summary.tasks
    assert_in_delta t1.success_rate, 2 / 3, 1.0e-9
    assert [1.0, 2.0, 1.5] = Enum.map(t1.personas, & &1.ratio)
    assert_in_delta t1.mean_ratio, 1.5, 1.0e-9

    assert [%{persona_id: "u03", element: "Continuar", last_thought: "não sei"} = stuck] =
             t1.stuck

    assert stuck.screen =~ "button"

    markdown = Report.render(summary, %{seed: 42, models: %{usability: "sonnet-4.5"}})
    assert markdown =~ "2/3"
    assert markdown =~ "| t1 | u01 | yes | 1.0 "
    assert markdown =~ "| t1 | u02 | yes | 2.0 "
    assert markdown =~ ~s{| t1 | u03 | no | 1.5 (6 ÷ 4) | element "Continuar" — "não sei" |}
    assert markdown =~ "Graus de prova:"
    assert markdown =~ "[executed]"
    assert markdown =~ "[judged]"
    assert markdown =~ "Calibrated with real data: no"
    assert markdown =~ "sonnet-4.5"
    assert markdown =~ "Seed: 42"
  end

  test "the sections come in the order of the contract" do
    funnel = [
      %{
        variant: "a",
        sessions: 2,
        completed: 1,
        intent_mean: 3.5,
        stages: [%{stage: "oferta", reached: 2, continued: 1}]
      }
    ]

    rules = %{correctives: [], notes: []}
    meta = %{seed: 7, scale: funnel, ab: @ab, rules: rules, calibrated?: true}
    markdown = Report.render(Report.summarize(three_personas()), meta)

    positions =
      for marker <- [
            "## Tasks",
            "## Funnel by stage",
            "## A/B",
            "## Seed and models",
            "## Token cost",
            "## Corrections and notes",
            "Graus de prova:",
            "Calibrated with real data: yes",
            "## Limits of simulated users"
          ] do
        {at, _} = :binary.match(markdown, marker)
        at
      end

    assert positions == Enum.sort(positions)
    assert markdown =~ "| a | oferta | 2 | 1 |"
  end

  test "the token cost sums the sessions and the persona builds of the usability layer" do
    summary = Report.summarize(three_personas())
    assert summary.usage == %{input: 315, output: 33}
    assert Report.render(summary, %{seed: 1}) =~ "| usability | 315 | 33 |"
  end

  test "an infrastructure stop is not counted in the rate; it becomes a note" do
    capped = result("u04", [%{task(false, 0, :token_cap) | id: "t1"}])
    summary = Report.summarize(three_personas() ++ [capped])

    assert [%{ran: 3, succeeded: 2}] = summary.tasks
    assert [%{persona_id: "u04", stop: :token_cap}] = summary.excluded
    assert Report.render(summary, %{seed: 1}) =~ "not counted: t1 · u04 (token_cap)"
  end
end
