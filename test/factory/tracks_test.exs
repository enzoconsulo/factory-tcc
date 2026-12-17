defmodule Factory.TracksTest do
  @moduledoc """
  Covers `Factory.Tracks` (routing by `domain`) and `Factory.Criteria.ProofLevel` (the mandatory
  proof-ladder label). Both are pure: no database.
  """

  use ExUnit.Case, async: true

  alias Factory.Criteria.ProofLevel
  alias Factory.Tracks

  doctest Factory.Tracks
  doctest Factory.Criteria.ProofLevel

  describe "Tracks.for_domain/1" do
    test "a missing domain (nil) routes to :software" do
      assert Tracks.for_domain(nil) == :software
    end

    test "the \"software\" domain routes to :software" do
      assert Tracks.for_domain("software") == :software
    end

    test "any other domain routes to :generic" do
      for domain <- ~w[presentation document data media generic something-else] do
        assert Tracks.for_domain(domain) == :generic
      end
    end
  end

  describe "Tracks.agent/2" do
    test "software track: executor, tester, reviewer" do
      assert Tracks.agent(:software, :builder) == "executor"
      assert Tracks.agent(:software, :verifier) == "tester"
      assert Tracks.agent(:software, :reviewer) == "reviewer"
    end

    test "generic track: builder, checker, generic-reviewer" do
      assert Tracks.agent(:generic, :builder) == "builder"
      assert Tracks.agent(:generic, :verifier) == "checker"
      assert Tracks.agent(:generic, :reviewer) == "generic-reviewer"
    end
  end

  describe "ProofLevel.close/2 — every criterion must be labelled" do
    test "all labelled with a ladder level: closes" do
      evaluations = [%{text: "a", level: :executed}, %{text: "b", level: :inspected}]
      assert {:ok, ^evaluations} = ProofLevel.close(evaluations, "")
    end

    test "a missing label (nil level) is an error naming the criterion" do
      evaluations = [%{text: "a", level: :executed}, %{text: "b", level: nil}]
      assert {:error, {:missing_label, ["b"]}} = ProofLevel.close(evaluations, "")
    end

    test "all unlabelled: all appear in the error list, in order" do
      evaluations = [%{text: "a", level: nil}, %{text: "b", level: nil}]
      assert {:error, {:missing_label, ["a", "b"]}} = ProofLevel.close(evaluations, "")
    end

    test "a level outside the ladder also counts as missing" do
      evaluations = [%{text: "a", level: :invented}]
      assert {:error, {:missing_label, ["a"]}} = ProofLevel.close(evaluations, "")
    end

    test "an empty list closes" do
      assert {:ok, []} = ProofLevel.close([], "")
    end
  end

  describe "ProofLevel.close/2 — judged requires a rubric with binary items" do
    @task_with_rubric """
    ## Goal
    Some goal.

    ## Rubric
    - each section opens with a thesis sentence
    - no slide has more than 6 lines

    ## Verification
    """

    test "judged with a non-empty rubric section: closes" do
      evaluations = [%{text: "visual taste", level: :judged}]
      assert {:ok, ^evaluations} = ProofLevel.close(evaluations, @task_with_rubric)
    end

    test "judged with no rubric section: error" do
      evaluations = [%{text: "visual taste", level: :judged}]
      text = "## Goal\nNo rubric here.\n"
      assert {:error, {:missing_rubric, ["visual taste"]}} = ProofLevel.close(evaluations, text)
    end

    test "judged with an empty rubric section: error" do
      evaluations = [%{text: "x", level: :judged}]
      text = "## Rubric\n\n## Other section\nnothing here\n"
      assert {:error, {:missing_rubric, ["x"]}} = ProofLevel.close(evaluations, text)
    end

    test "an executed criterion needs no rubric" do
      evaluations = [%{text: "a", level: :executed}]
      assert {:ok, ^evaluations} = ProofLevel.close(evaluations, "## Goal\nno rubric\n")
    end

    test "only the judged criteria without proof enter the error" do
      evaluations = [
        %{text: "executed ok", level: :executed},
        %{text: "judged without rubric", level: :judged}
      ]

      assert {:error, {:missing_rubric, ["judged without rubric"]}} =
               ProofLevel.close(evaluations, "## Goal\nno rubric\n")
    end
  end

  describe "ProofLevel.rubric/1" do
    test "no section: empty list" do
      assert ProofLevel.rubric("## Goal\nnothing\n") == []
    end

    test "with items: returns the item lines" do
      text = "## Rubric\n- first item\n- second item\n## After\nrest\n"
      assert ProofLevel.rubric(text) == ["- first item", "- second item"]
    end
  end

  describe "ProofLevel.judged_ratio/1" do
    test "no criteria: 0.0" do
      assert ProofLevel.judged_ratio([]) == 0.0
    end

    test "none judged: 0.0" do
      criteria = [%{level: :executed}, %{level: :inspected}]
      assert ProofLevel.judged_ratio(criteria) == 0.0
    end

    test "half judged: 0.5" do
      criteria = [%{level: :judged}, %{level: :executed}]
      assert ProofLevel.judged_ratio(criteria) == 0.5
    end

    test "all judged: 1.0" do
      criteria = [%{level: :judged}, %{level: :judged}]
      assert ProofLevel.judged_ratio(criteria) == 1.0
    end
  end
end
