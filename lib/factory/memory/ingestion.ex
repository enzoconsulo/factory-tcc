defmodule Factory.Memory.Ingestion do
  @moduledoc """
  Splits and indexes the project's HISTORY (decisions, review findings, verification reports,
  finished tasks) — not its code, which the code map already covers.

  `split/1` cuts a markdown file by SECTION (every `#`..`######` heading starts a new chunk) and
  never inside a fenced code block. Text before the first heading becomes the `"(preamble)"`
  chunk.

  `process/3` is incremental per chunk: it compares each chunk's sha256 with the stored one and
  only embeds and writes new or changed chunks. Choosing which files go into `sources` (e.g.
  those touched by a commit) is the caller's job; this module knows nothing about git. All new
  or changed chunks of one pass are embedded in a SINGLE `embed/1` call.
  """

  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias Factory.Memory.Chunk
  alias Factory.Memory.Dimension
  alias Factory.Repo

  @typedoc "A source to index: file path and its full, current content."
  @type source :: %{path: String.t(), content: String.t()}

  @typedoc "The result of one ingestion pass."
  @type result :: %{
          inserted: non_neg_integer(),
          updated: non_neg_integer(),
          unchanged: non_neg_integer(),
          embedder_calls: non_neg_integer()
        }

  @typedoc """
  The column `chunks.embedding` and the embedder in use have different dimensions. Returned by
  `process/3` without calling `embedder.embed/1`.
  """
  @type dimension_error :: {:error, {:dimension_mismatch, pos_integer(), pos_integer()}}

  @doc """
  Splits `content` into chunks by structure. Returns `[{identifier, body}]` in file order.
  `identifier` is the heading title (without `#`) or `"(preamble)"`; a repeated title gets a
  numeric suffix (`"Notes#1"`, `"Notes#2"`, ...) so each chunk's `source` stays unique.
  """
  @spec split(String.t()) :: [{String.t(), String.t()}]
  def split(content) do
    content
    |> String.split(~r/\r?\n/)
    |> group_by_section()
    |> Enum.map(&Enum.join(&1, "\n"))
    |> Enum.map(&String.trim_trailing/1)
    |> Enum.reject(&(&1 == ""))
    |> identify()
  end

  @doc """
  Indexes `sources` of `project_id`. `opts[:embedder]` overrides the adapter (default
  `Factory.Embedder.configured/0`).

  Before building any batch, checks that `chunks.embedding` and the embedder in use have the
  same dimension; if not, returns `t:dimension_error/0` without calling the embedder.
  """
  @spec process(pos_integer(), [source()], keyword()) :: result() | dimension_error()
  def process(project_id, sources, opts \\ []) do
    embedder = Keyword.get(opts, :embedder, Factory.Embedder.configured())

    case check_dimension(embedder) do
      :ok ->
        candidates =
          Enum.flat_map(sources, fn %{path: path, content: content} ->
            build_candidates(path, content)
          end)

        existing = load_hashes(project_id, Enum.map(candidates, & &1.source))

        {to_write, unchanged} =
          Enum.split_with(candidates, &(Map.get(existing, &1.source) != &1.hash))

        new_count = Enum.count(to_write, &(not Map.has_key?(existing, &1.source)))

        embedder_calls = write_batch(project_id, to_write, embedder)
        delete_stale(project_id, sources, candidates)

        %{
          inserted: new_count,
          updated: length(to_write) - new_count,
          unchanged: length(unchanged),
          embedder_calls: embedder_calls
        }

      error ->
        error
    end
  end

  # Unlike `Dimension.check/0`, this checks the embedder actually in use (which may come from
  # `opts[:embedder]`), reusing `Dimension.current/0` for the catalog read.
  @spec check_dimension(module()) :: :ok | dimension_error()
  defp check_dimension(embedder) do
    column = Dimension.current()
    embedder_dimension = embedder.dimensions()

    if column == embedder_dimension do
      :ok
    else
      {:error, {:dimension_mismatch, column, embedder_dimension}}
    end
  end

  defp build_candidates(path, content) do
    content
    |> split()
    |> Enum.map(fn {identifier, body} ->
      %{source: "#{path}##{identifier}", body: body, hash: Chunk.hash(body)}
    end)
  end

  # A heading removed or renamed (or a `Title#N` suffix that shifted) leaves its old chunk in the
  # table, and it would be retrieved forever as current history. Within each file just ingested,
  # whatever is not in the new candidate set goes.
  defp delete_stale(project_id, sources, candidates) do
    kept = MapSet.new(candidates, & &1.source)

    for %{path: path} <- sources do
      prefix = escape_like(path) <> "#%"

      stale =
        Chunk
        |> where([c], c.project_id == ^project_id and like(c.source, ^prefix))
        |> select([c], {c.id, c.source})
        |> Repo.all()
        |> Enum.reject(fn {_id, source} -> MapSet.member?(kept, source) end)
        |> Enum.map(&elem(&1, 0))

      if stale != [], do: Repo.delete_all(where(Chunk, [c], c.id in ^stale))
    end

    :ok
  end

  defp escape_like(text), do: String.replace(text, ["\\", "%", "_"], &("\\" <> &1))

  defp load_hashes(_project_id, []), do: %{}

  defp load_hashes(project_id, sources) do
    Chunk
    |> where([c], c.project_id == ^project_id and c.source in ^sources)
    |> select([c], {c.source, c.hash})
    |> Repo.all()
    |> Map.new()
  end

  defp write_batch(_project_id, [], _embedder), do: 0

  defp write_batch(project_id, to_write, embedder) do
    {:ok, vectors} = embedder.embed(Enum.map(to_write, & &1.body))

    to_write
    |> Enum.zip(vectors)
    |> Enum.each(fn {candidate, vector} -> write(project_id, candidate, vector) end)

    1
  end

  # Chunk and embedding are written in ONE transaction: otherwise a failed embedding UPDATE
  # would leave a chunk with a matching hash and a NULL embedding, which later passes would
  # treat as unchanged forever.
  defp write(project_id, candidate, vector) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        chunk =
          %Chunk{}
          |> Chunk.changeset(%{
            project_id: project_id,
            source: candidate.source,
            body: candidate.body,
            hash: candidate.hash
          })
          |> Repo.insert!(
            on_conflict: {:replace, [:body, :hash, :updated_at]},
            conflict_target: [:project_id, :source],
            returning: [:id]
          )

        set_embedding(chunk.id, vector)
      end)

    :ok
  end

  # The vector literal is inlined into the SQL text, not passed as `$N`: Postgrex cannot encode
  # pgvector's `vector` type. This is safe because `vector` only holds floats produced here, and
  # `Float.to_string/1` never emits characters that could escape the `[...]` literal.
  @spec set_embedding(pos_integer(), [float()]) :: :ok
  defp set_embedding(id, vector) do
    literal = "[" <> Enum.map_join(vector, ",", &Float.to_string/1) <> "]"

    _ =
      SQL.query!(
        Repo,
        "UPDATE chunks SET embedding = '#{literal}'::vector WHERE id = $1",
        [id]
      )

    :ok
  end

  # -- structural split --

  defp group_by_section(lines) do
    {sections, current, _in_block} = Enum.reduce(lines, {[], [], false}, &push_line/2)
    Enum.reverse([Enum.reverse(current) | sections])
  end

  defp push_line(line, {sections, current, in_block}) do
    fence? = fence?(line)
    opens_section? = not in_block and not fence? and heading?(line) and current != []

    cond do
      opens_section? -> {[Enum.reverse(current) | sections], [line], in_block}
      fence? -> {sections, [line | current], not in_block}
      true -> {sections, [line | current], in_block}
    end
  end

  defp fence?(line), do: line |> String.trim_leading() |> String.starts_with?("```")

  defp heading?(line), do: Regex.match?(~r/^\#{1,6}[ \t]+\S/, line)

  defp identify(sections) do
    titles = Enum.map(sections, &title/1)

    {identifiers, _counts} =
      Enum.map_reduce(titles, %{}, fn title, counts ->
        seen = Map.get(counts, title, 0)
        identifier = if seen == 0, do: title, else: "#{title}##{seen}"
        {identifier, Map.put(counts, title, seen + 1)}
      end)

    Enum.zip(identifiers, sections)
  end

  defp title(body) do
    first_line = body |> String.split(~r/\r?\n/, parts: 2) |> List.first()

    if heading?(first_line) do
      first_line |> String.trim_leading("#") |> String.trim()
    else
      "(preamble)"
    end
  end
end
