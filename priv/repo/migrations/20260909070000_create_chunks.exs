defmodule Factory.Repo.Migrations.CreateChunks do
  use Ecto.Migration

  # Raw SQL: `embedding` (pgvector) and the generated `search` tsvector have no equivalent in
  # the `Ecto.Migration` DSL.
  def up do
    execute("CREATE EXTENSION IF NOT EXISTS vector")

    execute("""
    CREATE TABLE chunks (
      id bigserial PRIMARY KEY,
      project_id bigint NOT NULL REFERENCES projects(id) ON DELETE CASCADE,
      source text NOT NULL,
      body text NOT NULL,
      hash text NOT NULL,
      embedding vector(384),
      search tsvector GENERATED ALWAYS AS (to_tsvector('english', body)) STORED,
      inserted_at timestamp(6) NOT NULL,
      updated_at timestamp(6) NOT NULL
    )
    """)

    execute("CREATE UNIQUE INDEX chunks_project_source_index ON chunks (project_id, source)")

    # HNSW with cosine distance (embedding vectors are normalized).
    execute(
      "CREATE INDEX chunks_embedding_hnsw_index ON chunks USING hnsw (embedding vector_cosine_ops)"
    )

    execute("CREATE INDEX chunks_search_gin_index ON chunks USING gin (search)")
  end

  def down do
    execute("DROP TABLE IF EXISTS chunks")
  end
end
