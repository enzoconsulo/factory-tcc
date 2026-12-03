defmodule Factory.Memory.DimensionTest do
  @moduledoc """
  `current/0` reads the catalog (not a constant), `check/0` distinguishes match from mismatch,
  `align!/0` changes the column type and deletes chunks (no-op when already matching), and a
  dimension outside `1..2000` is refused before any SQL.

  `async: false` because `align!/0` runs `ALTER TABLE` + `CREATE INDEX` on `chunks`, which takes
  an exclusive lock. The Ecto sandbox rolls back DDL at the end of each test, so the column
  returns to `vector(384)`.
  """

  use Factory.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias Factory.Memory.Chunk
  alias Factory.Memory.Dimension
  alias Factory.Projects.Project

  defmodule OtherDimensionEmbedder do
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: 8

    @impl true
    def embed(texts), do: {:ok, Enum.map(texts, fn _ -> List.duplicate(0.0, 8) end)}
  end

  defmodule OutOfRangeEmbedder do
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: 2001

    @impl true
    def embed(texts), do: {:ok, Enum.map(texts, fn _ -> List.duplicate(0.0, 2001) end)}
  end

  defp configure_embedder(module) do
    previous = Application.get_env(:factory, :embedder)
    Application.put_env(:factory, :embedder, module)

    on_exit(fn ->
      if previous do
        Application.put_env(:factory, :embedder, previous)
      else
        Application.delete_env(:factory, :embedder)
      end
    end)
  end

  defp create_chunk_with_embedding!(project_id, vector) do
    {:ok, %{id: id}} =
      %Chunk{}
      |> Chunk.changeset(%{
        project_id: project_id,
        source: "file.md#section",
        body: "body",
        hash: Chunk.hash("body")
      })
      |> Repo.insert()

    literal = "[" <> Enum.map_join(vector, ",", &Float.to_string/1) <> "]"

    SQL.query!(Repo, "UPDATE chunks SET embedding = '#{literal}'::vector WHERE id = $1", [id])

    id
  end

  setup do
    {:ok, project} =
      %Project{}
      |> Project.changeset(%{
        name: "Dimension-#{System.unique_integer([:positive])}",
        path: "/tmp/dimension"
      })
      |> Repo.insert()

    {:ok, project: project}
  end

  describe "current/0" do
    test "reads the REAL column dimension from the Postgres catalog, not a constant" do
      assert Dimension.current() == 384

      configure_embedder(OtherDimensionEmbedder)
      assert :ok = Dimension.align!()

      assert Dimension.current() == 8
    end
  end

  describe "check/0" do
    test "returns :ok when the column and the configured embedder match" do
      assert Dimension.check() == :ok
    end

    test "returns the named error when they differ" do
      configure_embedder(OtherDimensionEmbedder)

      assert Dimension.check() == {:error, {:dimension_mismatch, 384, 8}}
    end
  end

  describe "align!/0" do
    test "changes the column type, recreates the HNSW index and deletes the chunks", %{
      project: project
    } do
      create_chunk_with_embedding!(project.id, List.duplicate(0.1, 384))
      assert Repo.aggregate(Chunk, :count) == 1

      configure_embedder(OtherDimensionEmbedder)

      assert :ok = Dimension.align!()

      assert Dimension.current() == 8
      assert Repo.aggregate(Chunk, :count) == 0

      %{rows: [[indexdef]]} =
        SQL.query!(Repo, "SELECT indexdef FROM pg_indexes WHERE indexname = $1", [
          "chunks_embedding_hnsw_index"
        ])

      assert indexdef =~ "hnsw"
    end

    test "is a no-op that deletes nothing when column and embedder already match", %{
      project: project
    } do
      create_chunk_with_embedding!(project.id, List.duplicate(0.1, 384))

      assert :ok = Dimension.align!()

      assert Dimension.current() == 384
      assert Repo.aggregate(Chunk, :count) == 1
    end
  end

  describe "accepted range" do
    test "a dimension outside 1..2000 raises a named error before any SQL" do
      configure_embedder(OutOfRangeEmbedder)

      assert_raise Factory.Memory.Dimension.OutOfRange, fn ->
        Dimension.align!()
      end

      assert Dimension.current() == 384
    end
  end
end
