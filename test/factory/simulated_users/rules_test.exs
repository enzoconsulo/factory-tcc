defmodule Factory.SimulatedUsers.RulesTest do
  @moduledoc """
  The corrective rule of the simulated users (FAB-705.4), decided in code: one test per
  rule. Two different personas failing make a corrective; one ordinary persona failing is
  only a note; any accessibility failure is a corrective; slowness in half the panel is one.
  """

  use ExUnit.Case, async: true

  alias Factory.SimulatedUsers.Persona
  alias Factory.SimulatedUsers.Profile
  alias Factory.SimulatedUsers.Report
  alias Factory.SimulatedUsers.Rules
  alias Factory.SimulatedUsers.Session.Result

  defp result(id, task, accessibility \\ :none) do
    %Result{
      persona: %Persona{profile: %Profile{id: id, accessibility: accessibility}, narrative: "n"},
      tasks: [task]
    }
  end

  defp ok(steps \\ 4),
    do: %{id: "t1", success?: true, steps: steps, ideal_steps: 4, stop: :satisfied, stuck: nil}

  defp failed(element, screen \\ "tela") do
    %{
      id: "t1",
      success?: false,
      steps: 5,
      ideal_steps: 4,
      stop: :gave_up,
      stuck: %{screen: screen, element: element, last_thought: "desisto"}
    }
  end

  defp decide(results), do: results |> Report.summarize() |> Rules.decide()

  test "(a) failures in 2 personas: one corrective per distinct stuck element" do
    decision =
      decide([
        result("u01", failed("Continuar", "login")),
        result("u02", failed("Pagar", "checkout")),
        result("u03", failed("Continuar")),
        result("u04", ok())
      ])

    assert [
             %{task_id: "t1", element: "Continuar", screen: "login", personas: ["u01", "u03"]} =
               c1,
             %{task_id: "t1", element: "Pagar", screen: "checkout", personas: ["u02"]} = c2
           ] = decision.correctives

    assert c1.reason == :several_personas
    assert c2.reason == :several_personas
    assert decision.notes == []
  end

  test "(d) a failure of one ordinary persona is only a note, never a corrective" do
    decision =
      decide([result("u01", failed("Continuar")), result("u02", ok()), result("u03", ok())])

    assert decision.correctives == []

    assert [%{task_id: "t1", element: "Continuar", personas: ["u01"], reason: :single_persona}] =
             decision.notes
  end

  test "(c) a failure only of the :keyboard persona is an :accessibility corrective" do
    decision =
      decide([result("u01", failed("Menu"), :keyboard), result("u02", ok()), result("u03", ok())])

    assert [%{task_id: "t1", element: "Menu", personas: ["u01"], reason: :accessibility}] =
             decision.correctives

    assert decision.notes == []
  end

  test "(b) 3 of 4 personas at 3x the ideal steps make one :slow corrective of the task" do
    decision =
      decide([
        result("u01", ok(12)),
        result("u02", ok(12)),
        result("u03", ok(12)),
        result("u04", ok(4))
      ])

    assert [%{task_id: "t1", element: nil, screen: nil, reason: :slow} = slow] =
             decision.correctives

    assert slow.personas == ["u01", "u02", "u03"]
  end

  test "(b) below half of the panel is not slow" do
    decision =
      decide([result("u01", ok(12)), result("u02", ok(4)), result("u03", ok(4))])

    assert decision.correctives == []
  end

  test "the same point hit by rules (a) and (c) is one corrective, :accessibility prevails" do
    decision =
      decide([
        result("u01", failed("Menu")),
        result("u02", failed("Menu"), :screen_reader),
        result("u03", ok())
      ])

    assert [%{element: "Menu", reason: :accessibility, personas: ["u01", "u02"]}] =
             decision.correctives
  end
end
