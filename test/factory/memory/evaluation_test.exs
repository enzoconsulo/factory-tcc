defmodule Factory.Memory.EvaluationTest do
  @moduledoc """
  The answer key has 15 to 25 pairs from the factory's real history, recall@8 (and the
  keyword-only baseline) can be computed against the real corpus, and retrieval below the
  baseline SWITCHES OFF the context block (`Factory.Memory.Evaluation.build_safe_context/3`).

  `Factory.Memory.Evaluation` lives in `priv/evaluation/questions.exs` (outside `lib/`) and must
  be loaded explicitly.
  """

  use Factory.DataCase, async: false

  alias Factory.Memory.Chunk
  alias Factory.Memory.Evaluation
  alias Factory.Memory.Ingestion
  alias Factory.Projects.Project

  # Loaded in the module body (not in `setup_all`) so the compiler knows the module when it
  # checks the calls below.
  Code.require_file(Path.expand("../../../priv/evaluation/questions.exs", __DIR__))

  defp project! do
    %Project{}
    |> Project.changeset(%{
      name: "evaluation-project-#{System.unique_integer([:positive])}",
      path: "C:/tmp/evaluation"
    })
    |> Repo.insert!()
  end

  # Ingests a history corpus laid out like a project's `_management/`. The factory's real
  # history is not shipped with this repository, so the corpus is a small English fixture
  # (`test/support/fixtures/evaluation_corpus/`) that contains every target phrase of the
  # answer key. Reads from disk, never writes.
  @corpus_root Path.expand("../../support/fixtures/evaluation_corpus", __DIR__)

  defp ingest_real_history!(project_id) do
    root = @corpus_root

    paths =
      Path.wildcard(Path.join(root, "_management/tasks/*.md")) ++
        Enum.map(~w[GUIDE.md DECISIONS.md PROGRESS.md], &Path.join(root, "_management/#{&1}"))

    sources =
      Enum.map(paths, fn path ->
        %{path: Path.relative_to(path, root), content: File.read!(path)}
      end)

    Ingestion.process(project_id, sources)
  end

  describe "answer_key/0" do
    test "has 15 to 25 pairs, each with a non-empty question and target phrase" do
      answer_key = Evaluation.answer_key()

      assert length(answer_key) in 15..25

      for {question, target_phrase} <- answer_key do
        assert is_binary(question) and String.trim(question) != ""
        assert is_binary(target_phrase) and String.trim(target_phrase) != ""
      end
    end
  end

  describe "measure_all_modes/2 — the three modes, each with recall@8, recall@1 and MRR" do
    test "runs the three Search modes and records the three metrics for each" do
      project = project!()

      sources = [
        %{
          path: "doc.md",
          content: "# Title\ntool confinement used in this factory.\n"
        }
      ]

      assert %{inserted: inserted} = Ingestion.process(project.id, sources)
      assert inserted > 0

      answer_key = [{"tool confinement", "tool confinement"}]

      metrics = Evaluation.measure_all_modes(project.id, answer_key: answer_key)

      for mode <- [:hybrid, :vector, :text] do
        m = Map.fetch!(metrics, mode)
        assert m.questions == 1

        for key <- [:recall_at_8, :recall_at_1, :mrr] do
          value = Map.fetch!(m, key)

          assert is_float(value) and value >= 0.0 and value <= 1.0,
                 "#{mode}.#{key} = #{inspect(value)} outside [0,1]"
        end
      end
    end
  end

  describe "measure/2 and baseline/2 — against this factory's REAL corpus" do
    setup do
      project = project!()
      result = ingest_real_history!(project.id)

      assert result.inserted > 0,
             "ingestion stored no chunk — is the _management/ corpus empty?"

      %{project: project}
    end

    # Merged into one test (they were three): each separate test ingested the REAL corpus of
    # `_management/` again, and ingestion is the dominant cost of the suite. The three checks
    # still prove exactly what they proved, against ONE ingestion.
    test "recall@8 is computed over the answer key, the baseline finds a right answer, " <>
           "and the actuator switches the block off when retrieval falls below it",
         %{project: project} do
      current = Evaluation.measure(project.id)
      floor = Evaluation.baseline(project.id)

      assert current.questions == length(Evaluation.answer_key())
      assert current.recall_at_8 >= 0.0 and current.recall_at_8 <= 1.0
      assert floor.questions == current.questions
      assert floor.recall_at_8 >= 0.0 and floor.recall_at_8 <= 1.0

      # Otherwise the actuator check below would prove little: a searcher that never finds
      # anything would tie with a zero floor instead of falling below it.
      assert floor.recall_at_8 > 0.0,
             "keyword search found no right answer in the real corpus — " <>
               "check that the answer key still matches the current text of _management/"

      {question, _target_phrase} = hd(Evaluation.answer_key())

      # A searcher that never finds anything is, by construction, below any baseline that finds
      # at least one right answer (proved above).
      bad_searcher = fn _project_id, _term -> [] end

      assert Evaluation.build_safe_context(project.id, question, searcher: bad_searcher) ==
               nil
    end
  end

  describe "measure/2 and build_safe_context/3 — searcher returning {:error, reason}" do
    test "measure/2 treats {:error, reason} as a question not found, without crashing" do
      project = project!()

      failing_searcher = fn _project_id, _term ->
        {:error, {:query_embedding, :service_down}}
      end

      result = Evaluation.measure(project.id, searcher: failing_searcher)

      assert result.recall_at_8 == 0.0
      assert result.mean_position == nil
    end

    test "build_safe_context/3 SWITCHES OFF the block when the searcher errors, instead of crashing" do
      project = project!()

      # The REAL corpus is not needed here: one small chunk that keyword search finds is enough
      # to keep the baseline above zero, which is what proves "the actuator still switches the
      # block off with a non-zero floor".
      sources = [
        %{path: "doc.md", content: "no precompiled XLA archive available for this target"}
      ]

      assert %{inserted: inserted} = Ingestion.process(project.id, sources)
      assert inserted > 0

      failing_searcher = fn _project_id, _term ->
        {:error, {:query_embedding, :service_down}}
      end

      assert Evaluation.build_safe_context(project.id, "any question", searcher: failing_searcher) ==
               nil
    end

    test "build_safe_context/3 does not crash when the searcher errors AND the baseline is zero" do
      # With no corpus the text floor is 0.0, so `0.0 < 0.0` is false and the actuator reaches
      # `Context.build/3` with the failing searcher; it must still run without the block.
      project = project!()

      failing_searcher = fn _project_id, _term ->
        {:error, {:query_embedding, :service_down}}
      end

      assert Evaluation.build_safe_context(project.id, "any question", searcher: failing_searcher) ==
               nil
    end
  end

  describe "below_baseline?/2 — the comparison alone" do
    test "a higher recall is not below the baseline" do
      refute Evaluation.below_baseline?(%{recall_at_8: 0.7}, %{recall_at_8: 0.6})
    end

    test "a lower recall is below the baseline" do
      assert Evaluation.below_baseline?(%{recall_at_8: 0.5}, %{recall_at_8: 0.6})
    end

    test "an equal recall is not below (a tie does not switch off)" do
      refute Evaluation.below_baseline?(%{recall_at_8: 0.6}, %{recall_at_8: 0.6})
    end
  end

  describe "build_safe_context/3 — the block still goes in when retrieval is good" do
    test "with PERFECT retrieval (above the floor, which is zero on an empty project), the block goes in" do
      project = project!()

      test_answer_key = [{"test question", "unique-right-answer"}]

      perfect_searcher = fn _project_id, question ->
        [
          %Chunk{
            id: 1,
            project_id: project.id,
            source: "test",
            body: question <> " unique-right-answer"
          }
        ]
      end

      result =
        Evaluation.build_safe_context(project.id, "test question",
          searcher: perfect_searcher,
          answer_key: test_answer_key
        )

      refute is_nil(result)
      assert result =~ "unique-right-answer"
    end
  end
end
