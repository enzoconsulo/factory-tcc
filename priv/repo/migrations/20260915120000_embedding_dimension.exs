defmodule Factory.Repo.Migrations.EmbeddingDimension do
  @moduledoc """
  Makes `chunks.embedding` match the dimension of the embedder configured when this migration
  runs, instead of a fixed `vector(384)`. `up/0` delegates to
  `Factory.Memory.Dimension.align!/0`.

  With the default 384-dimension embedder (tests and a fresh dev database) this is a no-op.
  With another dimension, existing chunks are deleted: the corpus is derivable and the next
  ingestion pass rebuilds it. Switching models later is not a new migration: call
  `Factory.Memory.Dimension.align!/0` again and re-run ingestion.
  """

  use Ecto.Migration

  def up do
    Factory.Memory.Dimension.align!()
  end

  # `align!/0` only targets the currently configured embedder, so rollback writes the SQL
  # directly, back to the 384 dimensions created by `create_chunks`.
  def down do
    execute("DROP INDEX IF EXISTS chunks_embedding_hnsw_index")
    execute("DELETE FROM chunks")
    execute("ALTER TABLE chunks ALTER COLUMN embedding TYPE vector(384)")

    execute(
      "CREATE INDEX chunks_embedding_hnsw_index ON chunks USING hnsw (embedding vector_cosine_ops)"
    )
  end
end
