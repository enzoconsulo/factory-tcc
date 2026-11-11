defmodule Factory.Memory.Search do
  @moduledoc """
  Answers "was this already solved here, and what was decided?" by retrieving the most relevant
  chunks of the project's history. Three modes, chosen by `opts[:mode]`:

    * `:vector` — semantic proximity only (`embedding <=> query`);
    * `:text`   — full-text search only (`ts_rank_cd` over `plainto_tsquery`);
    * `:hybrid` — both, fused by Reciprocal Rank Fusion with constant `opts[:k]`.

  Vectors miss proper names (an option called `--require` means nothing to an embedding) and
  full-text search misses synonyms, so each covers the other's gap. Pure modes run only their
  own half; `:text` never calls the embedder.

  The default (`default_mode/0`) is `:hybrid`, overridable with `config :factory, :search_mode`.
  It was chosen by measurement on the evaluation answer key (recall@8: hybrid 0.667, vector
  0.619, text 0.048; hybrid and vector tie on recall@1). The text half stays even though it
  scores worst alone, because it is what finds proper names.

  Each mode is a single SQL statement. Queries touching `embedding` start with a
  `MATERIALIZED` CTE that filters by `project_id` first: otherwise the planner may scan the
  approximate HNSW index in distance order and filter by project afterwards, which can return
  fewer results than requested (or none) when other projects' rows are closer to the query.
  Sorting the already-filtered set is exact; giving up the HNSW index is acceptable at the
  expected corpus size per project.

  The term is embedded as a QUERY (`Factory.Embedder.embed_query/2`), while ingestion embeds
  documents; for adapters with per-type prefixes (`Embedder.Ollama`) this matters for quality.
  """

  alias Ecto.Adapters.SQL
  alias Factory.Memory.Chunk
  alias Factory.Repo

  @candidate_limit 40
  @rrf_k 60
  @result_limit 8

  @default_mode :hybrid

  @modes [:hybrid, :vector, :text]

  @doc "The three retrieval modes accepted by `search/3`."
  @spec modes() :: [:hybrid | :vector | :text]
  def modes, do: @modes

  @doc """
  The default mode: `config :factory, :search_mode`, or `#{inspect(@default_mode)}` when not
  configured.
  """
  @spec default_mode() :: :hybrid | :vector | :text
  def default_mode, do: Application.get_env(:factory, :search_mode, @default_mode)

  @doc """
  Searches `term` within `project_id`, returning up to #{@result_limit} `Factory.Memory.Chunk`
  structs, most relevant first.

    * `opts[:mode]` — `:hybrid`, `:vector` or `:text` (default `default_mode/0`).
    * `opts[:k]` — the RRF constant for `:hybrid` (default #{@rrf_k}); ignored by pure modes.
    * `opts[:embedder]` — overrides the embedder (default `Factory.Embedder.configured/0`).

  If the embedder returns `{:error, reason}`, returns `{:error, {:query_embedding, reason}}`.
  `:text` mode never embeds, so it never fails because of the embedder.
  """
  @spec search(pos_integer(), String.t(), keyword()) :: [Chunk.t()] | {:error, term()}
  def search(project_id, term, opts \\ []) when is_binary(term) do
    mode = Keyword.get(opts, :mode, default_mode())
    k = Keyword.get(opts, :k, @rrf_k)

    case mode do
      :text ->
        search_text(project_id, term)

      _embedded ->
        embedder = Keyword.get(opts, :embedder, Factory.Embedder.configured())

        case Factory.Embedder.embed_query([term], embedder) do
          {:ok, [vector]} -> search_with_vector(project_id, term, vector, mode, k)
          {:error, reason} -> {:error, {:query_embedding, reason}}
        end
    end
  end

  # The vector literal is inlined into the SQL text because Postgrex cannot encode pgvector's
  # `vector` type. Safe: it only holds floats produced by the embedder, and `k` is always an
  # integer (guard below).
  defp search_with_vector(project_id, _term, vector, :vector, _k) do
    literal = literal(vector)

    sql = """
    WITH candidates AS MATERIALIZED (
      SELECT id, project_id, source, body, hash, embedding
        FROM chunks
       WHERE project_id = $1
    )
    SELECT id, project_id, source, body, hash
      FROM candidates
     ORDER BY embedding <=> '#{literal}'::vector
     LIMIT $2
    """

    run(sql, [project_id, @result_limit])
  end

  defp search_with_vector(project_id, term, vector, :hybrid, k) when is_integer(k) do
    literal = literal(vector)

    # `websearch_to_tsquery` is built inside Postgres from a plain text parameter, since Postgrex has
    # no extension for the `tsquery` type either.
    sql = """
    WITH candidates AS MATERIALIZED (
      SELECT id, embedding
        FROM chunks
       WHERE project_id = $1
    ),
    semantic AS (
      SELECT id, RANK() OVER (ORDER BY embedding <=> '#{literal}'::vector) AS pos
        FROM candidates
       ORDER BY embedding <=> '#{literal}'::vector
       LIMIT #{@candidate_limit}
    ),
    textual AS (
      SELECT id, RANK() OVER (ORDER BY ts_rank_cd(search, websearch_to_tsquery('english', $2)) DESC) AS pos
        FROM chunks
       WHERE project_id = $1 AND search @@ websearch_to_tsquery('english', $2)
       LIMIT #{@candidate_limit}
    ),
    fused AS (
      SELECT id,
             COALESCE(1.0 / (#{k} + semantic.pos), 0)
               + COALESCE(1.0 / (#{k} + textual.pos), 0) AS score
        FROM semantic
        FULL OUTER JOIN textual USING (id)
    )
    SELECT c.id, c.project_id, c.source, c.body, c.hash
      FROM fused f
      JOIN chunks c ON c.id = f.id
     ORDER BY f.score DESC
     LIMIT $3
    """

    run(sql, [project_id, text_query(term), @result_limit])
  end

  # Same shape as the text half of `:hybrid` (and the baseline in `Factory.Memory.Evaluation`).
  defp search_text(project_id, term) do
    sql = """
    SELECT id, project_id, source, body, hash
      FROM chunks
     WHERE project_id = $1 AND search @@ websearch_to_tsquery('english', $2)
     ORDER BY ts_rank_cd(search, websearch_to_tsquery('english', $2)) DESC
     LIMIT $3
    """

    run(sql, [project_id, text_query(term), @result_limit])
  end

  # The term is a title plus a goal (tens of words). ANDing every lexeme (`plainto_tsquery`)
  # makes the text half match almost nothing, so the words are joined with OR and
  # `ts_rank_cd` ranks the chunks that hold more of them first. Only letters and digits survive,
  # so no web-search operator (quotes, `-`, `or`) can come from the task text itself.
  defp text_query(term) do
    words =
      ~r/[\p{L}\p{N}_]+/u
      |> Regex.scan(String.downcase(term))
      |> List.flatten()
      |> Enum.reject(&(&1 == "or"))
      |> Enum.uniq()

    if words == [], do: term, else: Enum.join(words, " or ")
  end

  defp literal(vector), do: "[" <> Enum.map_join(vector, ",", &Float.to_string/1) <> "]"

  defp run(sql, params) do
    %{rows: rows} = SQL.query!(Repo, sql, params)

    Enum.map(rows, fn [id, project_id, source, body, hash] ->
      %Chunk{id: id, project_id: project_id, source: source, body: body, hash: hash}
    end)
  end
end
