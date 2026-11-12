defmodule Factory.Catalog do
  @moduledoc """
  The curated specialist catalog in `priv/specialists/` — reading and FORMAT checking, never
  content checking. The content is curated by hand (see `priv/specialists/INDEX.md`); this
  module only refuses an entry that is outside the format the INDEX promises.

  Pure: no database call. The only effect is reading files from the catalog directory, which
  defaults to `priv/specialists` and can be replaced with `opts[:directory]` — that is how
  the tests point at a `tmp` directory without touching the real catalog (Plus FAB-707.6).
  """

  alias Factory.Index.RawWildcard

  @default_directory "priv/specialists"
  @index_file "INDEX.md"

  @required_fields ~w(id version origin license reviewed remove-when proof)
  @min_words 200
  @max_words 450

  # A row of the INDEX.md table: id and the "when to use" cell.
  @row_in_table ~r/^\|\s*`([a-z0-9-]+)`\s*\|([^|\r\n]*)\|/m

  @typedoc "One catalog entry, already read from disk."
  @type entry :: %{
          id: String.t(),
          file: String.t(),
          fields: %{String.t() => String.t()},
          body: String.t()
        }

  @doc """
  Lists the catalog entries — every `*.md` in the directory except `INDEX.md` — ordered by id.
  """
  @spec list(keyword()) :: [entry()]
  def list(opts \\ []) do
    directory = directory(opts)

    # Raw, off `file_server_2`: every dispatch lists the catalog several times, and each listing
    # was a directory walk plus one server call per file, queued behind the whole VM (FAB-503.5).
    files =
      directory
      |> Path.join("*.md")
      |> RawWildcard.wildcard()
      |> Enum.reject(&(Path.basename(&1) == @index_file))

    # One dispatch asks for the list many times (`get/2` per id, the index, the selection):
    # parsing 30+ files each time is waste. The cache is per directory and valid while every
    # file keeps its name, size and mtime. Still one stat per file: no portable call returns
    # the mtimes of a whole directory, and the directory's own mtime does not move when a file
    # is edited in place; raw, a stat is a system call, not a message.
    stamp = Enum.map(files, &{&1, file_stamp(&1)})
    key = {__MODULE__, :list, directory}

    case :persistent_term.get(key, nil) do
      {^stamp, entries} ->
        entries

      _ ->
        entries = files |> Enum.map(&load/1) |> Enum.sort_by(& &1.id)
        :persistent_term.put(key, {stamp, entries})
        entries
    end
  end

  defp file_stamp(path) do
    case :file.read_file_info(path, [:raw, time: :posix]) do
      {:ok, info} -> info |> File.Stat.from_record() |> then(&{&1.mtime, &1.size})
      {:error, _reason} -> nil
    end
  end

  @doc "The entry with this `id`, or `nil` when it does not exist in the directory."
  @spec get(String.t(), keyword()) :: entry() | nil
  def get(id, opts \\ []) do
    Enum.find(list(opts), &(&1.id == id))
  end

  @doc """
  The labels of an entry: the comma-separated `labels` field, trimmed. An empty list when the
  field is absent. Labels are the vocabulary shared with `Factory.Stack` (`react`, `elixir`,
  `node`...); `Factory.Catalog.Selection` matches them by exact equality.
  """
  @spec labels(entry()) :: [String.t()]
  def labels(entry) do
    case Map.get(entry.fields, "labels") do
      nil -> []
      value -> parse_labels(value)
    end
  end

  @doc "Is the entry retired (`retired: yes` in the frontmatter)? Selection never injects it."
  @spec retired?(entry()) :: boolean()
  def retired?(entry), do: Map.get(entry.fields, "retired") == "yes"

  @doc """
  One line per ACTIVE (non-retired) entry for the dispatch index: `{id, summary}`, ordered by id.
  The summary is the "when to use" cell of the entry's row in `INDEX.md`; an entry with no row
  falls back to its labels. Pure and deterministic: the same directory yields the same list.
  """
  @spec summaries(keyword()) :: [{String.t(), String.t()}]
  def summaries(opts \\ []) do
    rows = index_rows(opts)

    opts
    |> list()
    |> Enum.reject(&retired?/1)
    |> Enum.map(fn entry -> {entry.id, Map.get(rows, entry.id) || fallback_summary(entry)} end)
  end

  defp fallback_summary(entry) do
    case labels(entry) do
      [] -> "catalog entry"
      labels -> "for: " <> Enum.join(labels, ", ")
    end
  end

  defp index_rows(opts) do
    case read(Path.join(directory(opts), @index_file)) do
      {:ok, content} ->
        @row_in_table
        |> Regex.scan(content)
        |> Map.new(fn [_all, id, summary] -> {id, String.trim(summary)} end)

      {:error, _reason} ->
        %{}
    end
  end

  @doc """
  The problems of ONE entry: a required field missing or empty, a `version` that is not an
  integer, a `reviewed` that is not an ISO date, an `id` that does not match the file name, a
  body outside the 200-450 word range, and absence from the `INDEX.md` table. An empty list
  when the entry is correct.
  """
  @spec validate(entry(), keyword()) :: [String.t()]
  def validate(entry, opts \\ []) do
    []
    |> field_problems(entry)
    |> id_problems(entry)
    |> body_problems(entry)
    |> index_problems(entry, opts)
    |> label_problems(entry)
    |> Enum.reverse()
  end

  @doc """
  Validates the whole catalog: each entry (`validate/2`) plus the ids the `INDEX.md` lists
  without a matching file — the side `validate/2` cannot reach, because it receives an entry
  that already exists. It is what `mix factory.catalog` prints.
  """
  @spec validate_catalog(keyword()) :: [{String.t(), String.t()}]
  def validate_catalog(opts \\ []) do
    entries = list(opts)

    entry_problems =
      Enum.flat_map(entries, fn entry ->
        Enum.map(validate(entry, opts), &{entry.file, &1})
      end)

    ids_with_file = Enum.map(entries, & &1.id)

    orphan_problems =
      opts
      |> index_ids()
      |> Enum.reject(&(&1 in ids_with_file))
      |> Enum.map(&{@index_file, "`#{&1}` is listed in INDEX.md but the file does not exist"})

    entry_problems ++ orphan_problems
  end

  @doc "The ids listed in the table of the directory's `INDEX.md`."
  @spec index_ids(keyword()) :: [String.t()]
  def index_ids(opts \\ []) do
    path = Path.join(directory(opts), @index_file)

    case read(path) do
      {:ok, content} -> extract_ids_from_table(content)
      {:error, _reason} -> []
    end
  end

  # --- reading --------------------------------------------------------------------------

  # `File.read/1` with `[:raw]` (FAB-503.5): `validate_catalog/1` reads the INDEX once per entry.
  defp read(path), do: :file.read_file(path, [:raw])

  defp load(path) do
    content =
      case read(path) do
        {:ok, content} -> content
        {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: path
      end

    {fields, body} = split_frontmatter(content)

    %{
      id: fields["id"] || id_from_file(path),
      file: Path.basename(path),
      fields: fields,
      body: body
    }
  end

  # Simple frontmatter, `key: value`, never real YAML — no catalog entry needs a list or a
  # nested map.
  @frontmatter ~r/\A---\r?\n(.*?)\r?\n---\r?\n?(.*)\z/s
  @field_line ~r/^([a-zA-Z-]+):\s*(.*)$/

  defp split_frontmatter(content) do
    case Regex.run(@frontmatter, content) do
      [_all, block, rest] -> {parse_lines(block), String.trim(rest)}
      nil -> {%{}, String.trim(content)}
    end
  end

  defp parse_lines(block) do
    block
    |> String.split(~r/\r?\n/)
    |> Enum.reduce(%{}, fn line, fields ->
      case Regex.run(@field_line, line) do
        [_all, key, value] -> Map.put(fields, key, strip_quotes(value))
        nil -> fields
      end
    end)
  end

  defp strip_quotes(value), do: value |> String.trim() |> String.trim("\"")

  defp id_from_file(path), do: Path.basename(path, ".md")

  # --- format validation -----------------------------------------------------------------

  defp field_problems(problems, entry) do
    missing =
      Enum.filter(@required_fields, fn field ->
        value = Map.get(entry.fields, field)
        is_nil(value) or value == ""
      end)

    problems
    |> add(Enum.map(missing, &"field `#{&1}` missing or empty"))
    |> version_problem(entry)
    |> reviewed_problem(entry)
  end

  defp version_problem(problems, entry) do
    case Map.get(entry.fields, "version") do
      nil ->
        problems

      value ->
        case Integer.parse(value) do
          {_integer, ""} -> problems
          _other -> ["field `version` is not an integer: #{inspect(value)}" | problems]
        end
    end
  end

  defp reviewed_problem(problems, entry) do
    case Map.get(entry.fields, "reviewed") do
      nil ->
        problems

      value ->
        case Date.from_iso8601(value) do
          {:ok, _date} ->
            problems

          {:error, _reason} ->
            ["field `reviewed` is not an ISO date: #{inspect(value)}" | problems]
        end
    end
  end

  defp id_problems(problems, entry) do
    expected = id_from_file(entry.file)

    case Map.get(entry.fields, "id") do
      ^expected ->
        problems

      other ->
        [
          "id #{inspect(other)} does not match the file name (expected #{inspect(expected)})"
          | problems
        ]
    end
  end

  defp body_problems(problems, entry) do
    words = count_words(entry.body)

    cond do
      words < @min_words ->
        ["body has #{words} word(s), below the minimum of #{@min_words}" | problems]

      words > @max_words ->
        ["body has #{words} word(s), above the maximum of #{@max_words}" | problems]

      true ->
        problems
    end
  end

  defp count_words(text), do: text |> String.split(~r/\s+/, trim: true) |> length()

  defp index_problems(problems, entry, opts) do
    if entry.id in index_ids(opts) do
      problems
    else
      ["id `#{entry.id}` is not listed in the INDEX.md table" | problems]
    end
  end

  @valid_label ~r/\A[a-z0-9-]+\z/

  # `labels` is optional in the format (an entry with none is simply never selected by stack),
  # but when present it must be a non-empty list of `[a-z0-9-]+` terms.
  defp label_problems(problems, entry) do
    case Map.get(entry.fields, "labels") do
      nil ->
        problems

      value ->
        labels = parse_labels(value)
        invalid = Enum.reject(labels, &Regex.match?(@valid_label, &1))

        cond do
          labels == [] ->
            ["field `labels` is present but empty" | problems]

          invalid != [] ->
            ["field `labels` has items outside [a-z0-9-]+: #{inspect(invalid)}" | problems]

          true ->
            problems
        end
    end
  end

  defp parse_labels(value) do
    value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp add(problems, new), do: Enum.reduce(new, problems, &[&1 | &2])

  # --- INDEX.md ----------------------------------------------------------------------------

  @id_in_table ~r/^\|\s*`([a-z0-9-]+)`\s*\|/m

  defp extract_ids_from_table(content) do
    @id_in_table
    |> Regex.scan(content)
    |> Enum.map(fn [_all, id] -> id end)
  end

  # --- directory -----------------------------------------------------------------------------

  # WINDOWS TRAP: `Path.wildcard/1` returns `[]` for a pattern containing `\`, even when the
  # files exist. `System.tmp_dir!/0` and absolute Windows paths come with `\`, so normalise
  # before the wildcard.
  defp directory(opts) do
    opts
    |> Keyword.get(:directory, @default_directory)
    |> String.replace("\\", "/")
  end
end
