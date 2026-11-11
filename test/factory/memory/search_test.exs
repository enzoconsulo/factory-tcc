defmodule Factory.Memory.SearchTest do
  @moduledoc """
  The chunk found by BOTH searches ranks first, an exact term the vector misses is recovered by
  the text half, another project's chunk never appears, and each search is a single database
  round trip. The term is embedded through the QUERY path, and an embedder returning
  `{:error, _}` becomes a named error. Project filtering also survives an approximate HNSW scan
  crowded by other projects' neighbours.
  """

  use Factory.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias Factory.Embedder.Fake
  alias Factory.Memory.Chunk
  alias Factory.Memory.Search
  alias Factory.Projects.Project

  # Returns a FIXED vector per function (ignoring the input) to prove WHICH function search
  # calls. `Fake` would return the same vector for both paths.
  defmodule PerTypeEmbedder do
    @moduledoc false
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: 384

    @impl true
    def embed(texts),
      do: {:ok, Enum.map(texts, fn _ -> Fake.vector("document-vector") end)}

    @impl true
    def embed_query(texts),
      do: {:ok, Enum.map(texts, fn _ -> Fake.vector("query-vector") end)}
  end

  defmodule FailingEmbedder do
    @moduledoc false
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: 384

    @impl true
    def embed(_texts), do: {:error, :timeout}
  end

  defp project! do
    %Project{}
    |> Project.changeset(%{
      name: "search-project-#{System.unique_integer([:positive])}",
      path: "C:/tmp/search"
    })
    |> Repo.insert!()
  end

  # Inserts a chunk with a CONTROLLED embedding directly via SQL (the test needs the exact
  # vector). `search` is left out because Postgres generates it.
  defp insert_chunk!(project_id, source, body, vector) do
    literal = "[" <> Enum.map_join(vector, ",", &Float.to_string/1) <> "]"
    hash = Chunk.hash(body)

    %{rows: [[id]]} =
      SQL.query!(
        Repo,
        """
        INSERT INTO chunks (project_id, source, body, hash, embedding, inserted_at, updated_at)
        VALUES ($1, $2, $3, $4, '#{literal}'::vector, NOW(), NOW())
        RETURNING id
        """,
        [project_id, source, body, hash]
      )

    id
  end

  # Shifts one coordinate and renormalises: a vector very CLOSE to the base, with `epsilon`
  # controlling how close. Distinct epsilons avoid ties in the semantic RANK().
  defp nearby_vector(base_vector, epsilon) do
    [first | rest] = base_vector
    normalize([first + epsilon | rest])
  end

  defp normalize(vector) do
    norm = :math.sqrt(Enum.reduce(vector, 0.0, fn value, sum -> sum + value * value end))
    Enum.map(vector, &(&1 / norm))
  end

  setup do
    %{project: project!()}
  end

  describe "search/3 — reciprocal rank fusion" do
    test "the chunk found by BOTH searches (same vector and same term) ranks first", %{
      project: project
    } do
      term = "tool confinement"
      query_vector = Fake.vector(term)

      target =
        insert_chunk!(
          project.id,
          "target",
          "explains the tool confinement used in this factory.",
          query_vector
        )

      # found only by the vector: same vector, but the body lacks the term.
      _semantic_only =
        insert_chunk!(
          project.id,
          "semantic-only",
          "some random text, with no textual relation to the query.",
          query_vector
        )

      # found only by full-text search: has the term, but an unrelated vector.
      _text_only =
        insert_chunk!(
          project.id,
          "text-only",
          "this also talks about tool confinement, from another angle.",
          Fake.vector("a vector with no relation to the query")
        )

      result = Search.search(project.id, term, mode: :hybrid)

      assert [%Chunk{id: ^target} | _rest] = result
    end

    test "an exact term the vector misses (outside the semantic top 40) is recovered by the text half",
         %{project: project} do
      term = "flagrequire"
      query_vector = Fake.vector(term)

      # 40 chunks very CLOSE to the query fill the semantic LIMIT 40; none contains the term.
      decoys =
        for index <- 1..40 do
          vector = nearby_vector(query_vector, 0.0001 * index)

          insert_chunk!(
            project.id,
            "decoy##{index}",
            "filler text number #{index}, unrelated to the query.",
            vector
          )
        end

      # The target's vector is unrelated (outside the semantic top 40), but its body has the
      # exact term, so only the text half finds it.
      target =
        insert_chunk!(
          project.id,
          "target",
          "the flag name is flagrequire, and it locks the command.",
          Fake.vector("some other text, far from the previous one")
        )

      result = Search.search(project.id, term, mode: :hybrid)
      ids = Enum.map(result, & &1.id)

      refute target in decoys
      assert target in ids
    end
  end

  describe "search/3 — a long query is an OR of its words, not an AND" do
    test "a chunk holding only SOME of the words is found, the one holding more ranks first",
         %{project: project} do
      few = insert_chunk!(project.id, "few", "the rollout plan", Fake.vector("a"))

      more =
        insert_chunk!(project.id, "more", "rollout plan with a canary stage", Fake.vector("b"))

      insert_chunk!(project.id, "none", "completely unrelated prose", Fake.vector("c"))

      term = "rollout plan canary stage and also several words no chunk contains"

      assert [first, second] = Search.search(project.id, term, mode: :text)
      assert {first.id, second.id} == {more, few}
    end

    test "an operator typed in the task text is a plain word", %{project: project} do
      id = insert_chunk!(project.id, "s", "alpha beta", Fake.vector("a"))
      assert [%{id: ^id}] = Search.search(project.id, ~s(alpha OR -"beta"), mode: :text)
    end
  end

  describe "search/3 — project isolation" do
    test "another project's chunk never appears in the result", %{project: project} do
      other_project = project!()
      term = "recorded decision"
      query_vector = Fake.vector(term)

      own =
        insert_chunk!(
          project.id,
          "source",
          "recorded decision in this project.",
          query_vector
        )

      foreign =
        insert_chunk!(
          other_project.id,
          "source",
          "recorded decision in this project.",
          query_vector
        )

      result = Search.search(project.id, term, mode: :hybrid)
      ids = Enum.map(result, & &1.id)

      assert own in ids
      refute foreign in ids
      assert Enum.all?(result, &(&1.project_id == project.id))
    end
  end

  describe "search/3 — a single database round trip" do
    test "the whole search (both halves, fusion and chunk read) is ONE SQL query",
         %{project: project} do
      term = "single query"
      query_vector = Fake.vector(term)

      insert_chunk!(project.id, "source", "proof of single query.", query_vector)

      test_pid = self()
      handler_id = {:search_test_count, make_ref()}

      :telemetry.attach(
        handler_id,
        [:factory, :repo, :query],
        fn _event, _measurements, _metadata, _config -> send(test_pid, :query_executed) end,
        nil
      )

      Search.search(project.id, term, mode: :hybrid)

      :telemetry.detach(handler_id)

      count =
        Stream.repeatedly(fn ->
          receive do
            :query_executed -> :received
          after
            0 -> nil
          end
        end)
        |> Enum.take_while(&(&1 == :received))
        |> length()

      assert count == 1
    end
  end

  describe "search/3 — the term is embedded through the QUERY path" do
    test "with an embedder that returns different vectors per type, search finds the query chunk, not the document one",
         %{project: project} do
      term = "any term"

      document_chunk =
        insert_chunk!(
          project.id,
          "document",
          "text with no textual relation to it.",
          Fake.vector("document-vector")
        )

      query_chunk =
        insert_chunk!(
          project.id,
          "query",
          "another text with no textual relation to it.",
          Fake.vector("query-vector")
        )

      result = Search.search(project.id, term, embedder: PerTypeEmbedder, mode: :hybrid)

      assert [%Chunk{id: ^query_chunk} | _rest] = result
      assert document_chunk in Enum.map(result, & &1.id)
    end
  end

  describe "search/3 — failing embedder" do
    test "an embedder returning {:error, _} becomes a named error, not a MatchError", %{
      project: project
    } do
      assert {:error, {:query_embedding, :timeout}} =
               Search.search(project.id, "any term",
                 embedder: FailingEmbedder,
                 mode: :hybrid
               )
    end
  end

  describe "search/3 — :vector mode (semantic only)" do
    test "finds the chunk close by vector and does NOT run the text half", %{project: project} do
      term = "tool confinement"
      query_vector = Fake.vector(term)

      semantic_only =
        insert_chunk!(
          project.id,
          "semantic-only",
          "some random text, with no textual relation to the query.",
          query_vector
        )

      # 7 chunks close to the query, together with `semantic_only`, fill the 8 slots of the
      # :vector LIMIT and push `text_only` out of the top 8.
      for index <- 1..7 do
        insert_chunk!(
          project.id,
          "vector-decoy##{index}",
          "filler text number #{index}, unrelated to the query.",
          nearby_vector(query_vector, 0.0001 * index)
        )
      end

      # has the exact term but another vector: only the TEXT half would find it.
      text_only =
        insert_chunk!(
          project.id,
          "text-only",
          "this talks about tool confinement, from another angle.",
          Fake.vector("a vector with no relation to the query")
        )

      ids = project.id |> Search.search(term, mode: :vector) |> Enum.map(& &1.id)

      assert semantic_only in ids
      refute text_only in ids
    end
  end

  describe "search/3 — :text mode (words only)" do
    test "finds the chunk by term and does NOT run the semantic half", %{project: project} do
      term = "tool confinement"
      query_vector = Fake.vector(term)

      # same vector as the query but without the term: only the SEMANTIC half would find it.
      semantic_only =
        insert_chunk!(
          project.id,
          "semantic-only",
          "some random text, with no textual relation to the query.",
          query_vector
        )

      text_only =
        insert_chunk!(
          project.id,
          "text-only",
          "this talks about tool confinement, from another angle.",
          Fake.vector("a vector with no relation to the query")
        )

      ids = project.id |> Search.search(term, mode: :text) |> Enum.map(& &1.id)

      assert text_only in ids
      refute semantic_only in ids
    end

    test "does not embed the query — a failing embedder is never called", %{
      project: project
    } do
      term = "tool confinement"

      target =
        insert_chunk!(
          project.id,
          "target",
          "text about tool confinement in this factory.",
          Fake.vector("anything")
        )

      result = Search.search(project.id, term, mode: :text, embedder: FailingEmbedder)

      assert is_list(result)
      assert target in Enum.map(result, & &1.id)
    end
  end

  describe "search/3 — each mode is ONE database round trip" do
    for mode <- [:hybrid, :vector, :text] do
      test "mode #{mode} runs exactly one SQL query", %{project: project} do
        mode = unquote(mode)
        term = "single query per mode"
        insert_chunk!(project.id, "source", "proof of single query.", Fake.vector(term))

        test_pid = self()
        handler_id = {:search_test_mode, make_ref()}

        :telemetry.attach(
          handler_id,
          [:factory, :repo, :query],
          fn _e, _m, _md, _c -> send(test_pid, :query_executed) end,
          nil
        )

        Search.search(project.id, term, mode: mode)
        :telemetry.detach(handler_id)

        count =
          Stream.repeatedly(fn ->
            receive do
              :query_executed -> :received
            after
              0 -> nil
            end
          end)
          |> Enum.take_while(&(&1 == :received))
          |> length()

        assert count == 1
      end
    end
  end

  describe "search/3 — project isolation in EVERY mode" do
    for mode <- [:hybrid, :vector, :text] do
      test "mode #{mode}: another project's chunk never appears", %{project: project} do
        mode = unquote(mode)
        other = project!()
        term = "recorded decision"
        vector = Fake.vector(term)

        own = insert_chunk!(project.id, "source", "recorded decision here.", vector)
        foreign = insert_chunk!(other.id, "source", "recorded decision here.", vector)

        result = Search.search(project.id, term, mode: mode)
        ids = Enum.map(result, & &1.id)

        assert own in ids
        refute foreign in ids
        assert Enum.all?(result, &(&1.project_id == project.id))
      end
    end
  end

  describe "search/3 — :k is accepted in hybrid mode" do
    test "an explicit :k is accepted and returns a valid result", %{project: project} do
      term = "fusion with custom k"
      vector = Fake.vector(term)
      target = insert_chunk!(project.id, "target", "text about fusion with custom k.", vector)

      ids = project.id |> Search.search(term, mode: :hybrid, k: 1) |> Enum.map(& &1.id)

      assert target in ids
    end
  end

  describe "search/3 — HNSW does not lose project chunks to OTHER projects' neighbours" do
    test "with many closer decoys from ANOTHER project, BOTH project chunks appear",
         %{project: project} do
      other = project!()
      term = "approximate index neighbourhood"
      query_vector = Fake.vector(term)

      # Drop the `(project_id, source)` index inside this test transaction (rolled back by the
      # sandbox) so the planner has no selective index and would otherwise scan HNSW in
      # distance order and filter afterwards.
      SQL.query!(Repo, "DROP INDEX chunks_project_source_index", [])

      # 45 decoys (> default ef_search of 40) from ANOTHER project, closer than the real chunks.
      for index <- 1..45 do
        insert_chunk!(
          other.id,
          "decoy##{index}",
          "nothing to do with the query, decoy number #{index}.",
          nearby_vector(query_vector, 0.0000001 * index)
        )
      end

      project_vector = nearby_vector(query_vector, 0.01)

      target_1 =
        insert_chunk!(project.id, "target-1", "first chunk of the project.", project_vector)

      target_2 =
        insert_chunk!(project.id, "target-2", "second chunk of the project.", project_vector)

      # The table is too small for the planner to pick HNSW on its own; force it as a large
      # corpus would.
      SQL.query!(Repo, "SET LOCAL enable_seqscan = off", [])

      vector_ids = project.id |> Search.search(term, mode: :vector) |> Enum.map(& &1.id)
      assert target_1 in vector_ids
      assert target_2 in vector_ids

      hybrid_ids = project.id |> Search.search(term, mode: :hybrid) |> Enum.map(& &1.id)
      assert target_1 in hybrid_ids
      assert target_2 in hybrid_ids
    end
  end
end
