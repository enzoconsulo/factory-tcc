defmodule Factory.Memory.Dimension do
  @moduledoc """
  The vector dimension as a checkable fact rather than a constant scattered through the code.

  `current/0` reads the real dimension of `chunks.embedding` from the Postgres catalog,
  `configured/0` returns the configured embedder's dimension, `check/0` detects a mismatch and
  `align!/0` fixes it.

  `align!/0` deletes all chunks: a 768-dimension vector cannot be converted into a 384-dimension
  one, and leaving `embedding` NULL would make chunks silently invisible to similarity search
  (their hash would still match, so ingestion would never re-embed them). The corpus is
  derivable and is rebuilt by the next ingestion pass. When both dimensions already match,
  `align!/0` is a no-op.
  """

  alias Ecto.Adapters.SQL
  alias Factory.Repo

  @hnsw_index "chunks_embedding_hnsw_index"
  @accepted_range 1..2000

  defmodule OutOfRange do
    @moduledoc """
    Dimension outside what pgvector's HNSW index supports (up to 2,000). Raised before any SQL
    is built.
    """

    defexception [:dimension, :range]

    @impl true
    def message(%{dimension: dimension, range: range}) do
      "dimension #{dimension} outside the range accepted by the HNSW index (#{inspect(range)})"
    end
  end

  @doc """
  The real dimension of `chunks.embedding`, read from the Postgres catalog via `format_type/2`
  (which returns something like `"vector(384)"`).
  """
  @spec current() :: pos_integer()
  def current do
    %{rows: [[description]]} =
      SQL.query!(Repo, """
      SELECT format_type(atttypid, atttypmod)
        FROM pg_attribute
       WHERE attrelid = 'chunks'::regclass AND attname = 'embedding'
      """)

    [number] = Regex.run(~r/\((\d+)\)/, description, capture: :all_but_first)
    String.to_integer(number)
  end

  @doc "The configured embedder's dimension (`Factory.Embedder.dimensions/0`)."
  @spec configured() :: pos_integer()
  def configured, do: Factory.Embedder.dimensions()

  @doc """
  `:ok` when the column and the configured embedder have the same dimension, otherwise
  `{:error, {:dimension_mismatch, column, embedder}}`.
  """
  @spec check() :: :ok | {:error, {:dimension_mismatch, pos_integer(), pos_integer()}}
  def check do
    column = current()
    embedder = configured()

    if column == embedder do
      :ok
    else
      {:error, {:dimension_mismatch, column, embedder}}
    end
  end

  @doc """
  Brings `chunks.embedding` to `configured/0` in a single transaction: drops the HNSW index,
  deletes the chunks, changes the column type and recreates the index. No-op when the
  dimensions already match.

  Raises `Factory.Memory.Dimension.OutOfRange` if the configured dimension is outside
  `#{inspect(@accepted_range)}`, before any SQL runs.
  """
  @spec align!() :: :ok
  def align! do
    embedder = configured()

    if current() == embedder do
      :ok
    else
      validate_range!(embedder)

      {:ok, :ok} =
        Repo.transaction(fn ->
          _ = SQL.query!(Repo, "DROP INDEX IF EXISTS #{@hnsw_index}")
          _ = SQL.query!(Repo, "DELETE FROM chunks")

          _ =
            SQL.query!(
              Repo,
              "ALTER TABLE chunks ALTER COLUMN embedding TYPE vector(#{embedder})"
            )

          _ =
            SQL.query!(
              Repo,
              "CREATE INDEX #{@hnsw_index} ON chunks USING hnsw (embedding vector_cosine_ops)"
            )

          :ok
        end)

      :ok
    end
  end

  defp validate_range!(dimension) do
    if dimension in @accepted_range do
      :ok
    else
      raise OutOfRange, dimension: dimension, range: @accepted_range
    end
  end
end
