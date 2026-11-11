defmodule Factory.Memory.IngestionTest do
  @moduledoc """
  Structural split, incremental ingestion by chunk hash (only new/changed chunks are embedded
  and written), the HNSW and GIN indexes exist and are used, and one pass is ONE embedder call.

  Also: the column is created aligned with the configured embedder, the dimension guard refuses
  a mismatch BEFORE calling the embedder, and the whole stack (ingestion + indexes + hybrid
  search) works with a dimension other than 384.
  """

  use Factory.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias Factory.Embedder.Fake
  alias Factory.Memory.Chunk
  alias Factory.Memory.Dimension
  alias Factory.Memory.Ingestion
  alias Factory.Memory.Search
  alias Factory.Projects.Project

  # Counts `embed/1` calls without touching global application config.
  defmodule CountingEmbedder do
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: Fake.dimensions()

    @impl true
    def embed(texts) do
      Agent.update(__MODULE__, &(&1 + 1))
      Fake.embed(texts)
    end

    def start, do: Agent.start_link(fn -> 0 end, name: __MODULE__)
    def calls, do: Agent.get(__MODULE__, & &1)
  end

  # DECLARES 384 (so the dimension guard lets it through) but RETURNS a 1-element vector. The
  # guard can only check what `dimensions/0` claims, so the `UPDATE ... ::vector` fails in the
  # database — the scenario that the chunk+embedding transaction protects against.
  defmodule WrongDimensionEmbedder do
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: 384

    @impl true
    def embed(texts), do: {:ok, Enum.map(texts, fn _ -> [1.0] end)}
  end

  # Declares a dimension that does NOT match the column; counts calls to prove it stays at zero.
  defmodule OtherDimensionEmbedder do
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: 8

    @impl true
    def embed(texts) do
      Agent.update(__MODULE__, &(&1 + 1))
      {:ok, Enum.map(texts, fn _ -> List.duplicate(0.0, 8) end)}
    end

    def start, do: Agent.start_link(fn -> 0 end, name: __MODULE__)
    def calls, do: Agent.get(__MODULE__, & &1)
  end

  defp project! do
    %Project{}
    |> Project.changeset(%{
      name: "memory-project-#{System.unique_integer([:positive])}",
      path: "C:/tmp/memory"
    })
    |> Repo.insert!()
  end

  setup do
    {:ok, _} = CountingEmbedder.start()
    %{project: project!()}
  end

  @markdown """
  Text before any heading, the file preamble.

  ## Decision 6.2

  The database is the truth, the markdown is a generated artifact.

  ```elixir
  # this looks like a heading but it is INSIDE a code block
  def example, do: :ok
  ```

  After the code block, the section continues.

  ## Decision 6.3

  Another decision, with another reason.
  """

  describe "split/1" do
    test "splits by markdown heading, never inside a fenced code block" do
      chunks = Ingestion.split(@markdown)

      assert [
               {"(preamble)", "Text before any heading, the file preamble."},
               {"Decision 6.2", section_6_2},
               {"Decision 6.3", "## Decision 6.3\n\nAnother decision, with another reason."}
             ] = chunks

      assert section_6_2 =~ "```elixir"
      assert section_6_2 =~ "# this looks like a heading"
      assert section_6_2 =~ "After the code block, the section continues."
      refute section_6_2 =~ "## Decision 6.3"
    end

    test "a repeated title in the same file gets a suffix so the source stays unique" do
      markdown = "## Notes\nbody one\n\n## Notes\nbody two\n"

      assert [{"Notes", _}, {"Notes#1", _}] = Ingestion.split(markdown)
    end

    test "with no heading at all, the whole file becomes a single preamble chunk" do
      assert [{"(preamble)", "just a paragraph, no heading."}] =
               Ingestion.split("just a paragraph, no heading.")
    end
  end

  describe "process/3 — incremental by chunk hash" do
    test "the first pass indexes everything as new, in a single embedder call", %{
      project: project
    } do
      sources = [%{path: "_management/DECISIONS.md", content: @markdown}]

      result = Ingestion.process(project.id, sources, embedder: CountingEmbedder)

      assert result == %{
               inserted: 3,
               updated: 0,
               unchanged: 0,
               embedder_calls: 1
             }

      assert CountingEmbedder.calls() == 1
      assert Repo.aggregate(Chunk, :count) == 3

      chunks = Repo.all(Chunk)
      assert Enum.all?(chunks, &(&1.project_id == project.id))
      assert Enum.all?(chunks, &String.starts_with?(&1.source, "_management/DECISIONS.md#"))
    end

    test "a second pass with the SAME content reindexes nothing and does not call the embedder",
         %{project: project} do
      sources = [%{path: "_management/DECISIONS.md", content: @markdown}]

      Ingestion.process(project.id, sources, embedder: CountingEmbedder)
      updated_at_before = Repo.all(from c in Chunk, select: {c.source, c.updated_at})

      result = Ingestion.process(project.id, sources, embedder: CountingEmbedder)

      assert result == %{
               inserted: 0,
               updated: 0,
               unchanged: 3,
               embedder_calls: 0
             }

      assert CountingEmbedder.calls() == 1
      updated_at_after = Repo.all(from c in Chunk, select: {c.source, c.updated_at})
      assert Enum.sort(updated_at_before) == Enum.sort(updated_at_after)
    end

    test "only the chunk with a changed body is reindexed; the other two stay untouched", %{
      project: project
    } do
      sources = [%{path: "_management/DECISIONS.md", content: @markdown}]
      Ingestion.process(project.id, sources, embedder: CountingEmbedder)

      changed_markdown =
        String.replace(
          @markdown,
          "Another decision, with another reason.",
          "New reason, revised."
        )

      result =
        Ingestion.process(
          project.id,
          [%{path: "_management/DECISIONS.md", content: changed_markdown}],
          embedder: CountingEmbedder
        )

      assert result == %{
               inserted: 0,
               updated: 1,
               unchanged: 2,
               embedder_calls: 1
             }

      changed =
        Repo.get_by!(Chunk,
          project_id: project.id,
          source: "_management/DECISIONS.md#Decision 6.3"
        )

      assert changed.body =~ "New reason, revised."
    end

    test "a new file added in a later pass only adds new chunks", %{project: project} do
      sources = [%{path: "_management/DECISIONS.md", content: @markdown}]
      Ingestion.process(project.id, sources, embedder: CountingEmbedder)

      result =
        Ingestion.process(
          project.id,
          sources ++ [%{path: "_management/PROGRESS.md", content: "## Milestone\ntext"}],
          embedder: CountingEmbedder
        )

      assert result == %{
               inserted: 1,
               updated: 0,
               unchanged: 3,
               embedder_calls: 1
             }
    end

    test "a heading that disappeared from a file takes its chunk with it; other files stay",
         %{project: project} do
      other = %{path: "_management/PROGRESS.md", content: "## Milestone
text"}
      sources = [%{path: "_management/DECISIONS.md", content: @markdown}, other]
      Ingestion.process(project.id, sources, embedder: CountingEmbedder)

      renamed = String.replace(@markdown, "## Decision 6.3", "## Decision 6.4")

      Ingestion.process(project.id, [%{path: "_management/DECISIONS.md", content: renamed}],
        embedder: CountingEmbedder
      )

      sources_left =
        Chunk
        |> Repo.all()
        |> Enum.filter(&(&1.project_id == project.id))
        |> Enum.map(& &1.source)

      assert "_management/DECISIONS.md#Decision 6.4" in sources_left
      refute "_management/DECISIONS.md#Decision 6.3" in sources_left
      assert "_management/PROGRESS.md#Milestone" in sources_left
    end

    test "a failed embedding write leaves no chunk with a stored hash (atomic transaction)",
         %{project: project} do
      sources = [%{path: "_management/DECISIONS.md", content: "just a paragraph, no heading."}]

      assert_raise Postgrex.Error, fn ->
        Ingestion.process(project.id, sources, embedder: WrongDimensionEmbedder)
      end

      assert Repo.aggregate(Chunk, :count) == 0

      # A later pass with a healthy embedder still sees the chunk as NEW.
      result = Ingestion.process(project.id, sources, embedder: CountingEmbedder)
      assert result.inserted == 1
    end
  end

  describe "the HNSW and GIN indexes exist and are used" do
    setup %{project: project} do
      sources = [%{path: "_management/DECISIONS.md", content: @markdown}]
      Ingestion.process(project.id, sources, embedder: CountingEmbedder)
      :ok
    end

    test "nearest-neighbour search (embedding) uses the HNSW index", %{project: _project} do
      # `enable_seqscan = off` makes the planner prefer an available index. No `project_id`
      # filter: with 3 rows the planner would pick the btree on `project_id` instead.
      SQL.query!(Repo, "SET LOCAL enable_seqscan = off", [])

      vector = Fake.vector("any query")
      literal = "[" <> Enum.map_join(vector, ",", &Float.to_string/1) <> "]"

      %{rows: rows} =
        SQL.query!(
          Repo,
          "EXPLAIN SELECT id FROM chunks ORDER BY embedding <=> '#{literal}'::vector LIMIT 5",
          []
        )

      plan = rows |> List.flatten() |> Enum.join("\n")
      assert plan =~ "chunks_embedding_hnsw_index"
    end

    test "full-text search (search) uses the GIN index", %{project: _project} do
      SQL.query!(Repo, "SET LOCAL enable_seqscan = off", [])

      %{rows: rows} =
        SQL.query!(
          Repo,
          "EXPLAIN SELECT id FROM chunks WHERE search @@ plainto_tsquery('english', $1)",
          ["decision"]
        )

      plan = rows |> List.flatten() |> Enum.join("\n")
      assert plan =~ "chunks_search_gin_index"
    end
  end

  describe "dimension guard" do
    test "in the test database the column is created aligned with the configured embedder" do
      assert Dimension.current() == Factory.Embedder.dimensions()
      assert Dimension.check() == :ok
    end

    test "an embedder whose dimension differs from the column is refused before the batch, without calling it",
         %{project: project} do
      {:ok, _} = OtherDimensionEmbedder.start()
      sources = [%{path: "_management/DECISIONS.md", content: @markdown}]

      assert Ingestion.process(project.id, sources, embedder: OtherDimensionEmbedder) ==
               {:error, {:dimension_mismatch, 384, 8}}

      assert OtherDimensionEmbedder.calls() == 0
      assert Repo.aggregate(Chunk, :count) == 0
    end
  end

  describe "the stack works with a dimension other than 384" do
    test "with Embedder.Fake configured at 768, ingestion writes and hybrid search finds the right chunk",
         %{project: project} do
      previous = Application.get_env(:factory, Fake)
      Application.put_env(:factory, Fake, dimensions: 768)

      on_exit(fn ->
        if previous do
          Application.put_env(:factory, Fake, previous)
        else
          Application.delete_env(:factory, Fake)
        end
      end)

      assert :ok = Dimension.align!()
      assert Dimension.current() == 768

      sources = [%{path: "_management/DECISIONS.md", content: @markdown}]
      result = Ingestion.process(project.id, sources)

      assert result == %{
               inserted: 3,
               updated: 0,
               unchanged: 0,
               embedder_calls: 1
             }

      [first | _] = Search.search(project.id, "Decision 6.3")
      assert first.source == "_management/DECISIONS.md#Decision 6.3"
    end
  end
end
