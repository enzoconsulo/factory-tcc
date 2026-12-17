defmodule Factory.DesignLibrary do
  @moduledoc """
  A library of ready-made design: visual styles, type pairings, colour palettes and design
  languages, read from `priv/design-library/` (FAB-707.27).

  The data comes from two MIT repositories, pinned in `priv/design-library/THIRD_PARTY.md`:
  `styles.csv`, `typography.csv` and `colors.csv` from `ui-ux-pro-max-skill`, and one
  `languages/<id>/DESIGN.md` per design language from `awesome-design-md`. Only the data comes
  in; the recommender of the first repository does not (its picks were incoherent and the
  models ignored them).

  Two kinds of preset go to a prompt as a chosen direction: a **style** (one row of
  `styles.csv`, as a list of `- **column:** value` lines without the internal columns) and a
  **language** (the whole `DESIGN.md`). `presets_for/2` picks them for a request by word
  overlap, with no model and no network: the same text always gives the same list.

  The files are read raw on the first call and kept in `:persistent_term`. A malformed file is
  an error at load time that names the file, never an empty list.
  """

  alias Factory.RawFile

  @styles "styles.csv"
  @typography "typography.csv"
  @colors "colors.csv"
  @languages "languages"

  @style_columns ["Style ID", "Style Category", "Type", "Keywords", "Best For", "Status"]
  @pairing_columns [
    "Font Pairing Name",
    "Category",
    "Heading Font",
    "Body Font",
    "Mood/Style Keywords",
    "Best For",
    "Google Fonts URL"
  ]
  @palette_columns ["Product Type", "Primary", "Secondary", "Accent", "Background", "Foreground"]

  # Bookkeeping of the source table: ids, aliases, lifecycle and replacement pointers. They say
  # nothing about how the page should look, so they stay out of the prompt text.
  @internal_columns [
    "No",
    "Style ID",
    "Aliases",
    "Status",
    "Parent Style ID",
    "Replacement Domain",
    "Replacement ID"
  ]

  @palette_meta ["No", "Product Type", "Notes"]

  @stopwords ~w(a an and are as at be by for from has have in into is it its of on or our that
                the their this to with your you we not no all any can will than then very)

  @cache {__MODULE__, :library}

  @typedoc "A preset as it goes to a prompt."
  @type preset :: %{
          id: String.t(),
          kind: :style | :language,
          name: String.t(),
          category: String.t(),
          text: String.t()
        }

  @doc "The visual styles of `styles.csv`, ordered by id (the `Style ID` column)."
  @spec styles() :: [map()]
  def styles, do: library().styles

  @doc "The type pairings of `typography.csv`, ordered by id."
  @spec pairings() :: [map()]
  def pairings, do: library().pairings

  @doc "The colour palettes of `colors.csv`, ordered by id."
  @spec palettes() :: [map()]
  def palettes, do: library().palettes

  @doc "The design languages of `languages/`, ordered by id (the directory name)."
  @spec languages() :: [map()]
  def languages, do: library().languages

  @doc """
  The preset of a style or language id: `text` is what goes to the prompt.

      iex> Factory.DesignLibrary.preset("no-such-preset")
      {:error, :unknown_preset}
  """
  @spec preset(String.t()) :: {:ok, preset()} | {:error, :unknown_preset}
  def preset(id) do
    case Map.fetch(library().presets, id) do
      {:ok, entry} -> {:ok, entry.preset}
      :error -> {:error, :unknown_preset}
    end
  end

  @doc """
  The `n` presets closest to the request `text`, by how many of its words they share: the
  `Keywords` and `Best For` columns of a style, the header `description` of a language.

  Ties go by id. Deprecated styles are not offered. A category takes at most one preset (the
  `Type` column of a style; every language is in the category `"Design language"`), and with
  `n >= 2` the list has at least one language and one style. With fewer categories than `n`
  the list is shorter. The list comes ordered by closeness, then by id.
  """
  @spec presets_for(String.t(), integer()) :: [preset()]
  def presets_for(_text, n) when n <= 0, do: []

  def presets_for(text, n) do
    request = words(text)

    ranked =
      library().presets
      |> Map.values()
      |> Enum.reject(& &1.deprecated)
      |> Enum.map(&{MapSet.size(MapSet.intersection(request, &1.words)), &1.preset})
      |> Enum.sort_by(fn {score, preset} -> {-score, preset.id} end)

    ranked
    |> pick(n)
    |> Enum.sort_by(fn {score, preset} -> {-score, preset.id} end)
    |> Enum.map(&elem(&1, 1))
  end

  @doc "`{id, name, kind}` of every language and style, for a screen to offer them by name."
  @spec catalog() :: [{String.t(), String.t(), :style | :language}]
  def catalog do
    lib = library()
    for item <- lib.languages ++ lib.styles, do: {item.id, item.name, kind(item)}
  end

  @doc "The columns the module reads from each CSV file, by file name."
  @spec csv_columns() :: [{String.t(), [String.t()]}]
  def csv_columns,
    do: [{@styles, @style_columns}, {@typography, @pairing_columns}, {@colors, @palette_columns}]

  @doc """
  Reads the library in `dir`. `{:error, message}` names the file that is malformed.
  """
  @spec load(Path.t()) :: {:ok, map()} | {:error, String.t()}
  def load(dir) do
    with {:ok, styles} <- read_table(dir, @styles, @style_columns, &style/1),
         {:ok, pairings} <- read_table(dir, @typography, @pairing_columns, &pairing/1),
         {:ok, palettes} <- read_table(dir, @colors, @palette_columns, &palette/1),
         {:ok, languages} <- read_languages(dir),
         {:ok, presets} <- index_presets(styles, languages) do
      {:ok,
       %{
         styles: strip(styles),
         pairings: pairings,
         palettes: palettes,
         languages: strip(languages),
         presets: presets
       }}
    end
  end

  @doc """
  Parses CSV text (RFC 4180: quoted fields, doubled quotes, line breaks inside quotes, LF or
  CRLF) into rows of fields.

      iex> Factory.DesignLibrary.parse_csv(~s(a,b\\n"x, y","say ""hi\"""\\n))
      {:ok, [["a", "b"], ["x, y", ~s(say "hi")]]}
  """
  @spec parse_csv(binary()) :: {:ok, [[String.t()]]} | {:error, String.t()}
  def parse_csv(content) do
    case csv_rows(content) do
      {:ok, rows} -> {:ok, Enum.map(rows, &elem(&1, 1))}
      error -> error
    end
  end

  @doc """
  Parses the YAML header of a `DESIGN.md` (between the first two `---` lines) into a map of its
  top-level keys. Nested mappings become maps; `|` and `>` blocks become strings.

      iex> Factory.DesignLibrary.parse_header("---\\nname: X\\ncolors:\\n  ink: \\"#111\\"\\n---\\n# X\\n")
      {:ok, %{"name" => "X", "colors" => %{"ink" => "#111"}}}
  """
  @spec parse_header(binary()) :: {:ok, map()} | {:error, String.t()}
  def parse_header(content) do
    case content |> strip_bom() |> String.split(~r/\r?\n/) do
      ["---" | rest] -> header_lines(rest)
      _ -> {:error, "no YAML header (the first line is not ---)"}
    end
  end

  # -- cache --------------------------------------------------------------------------------

  defp library do
    case :persistent_term.get(@cache, nil) do
      nil ->
        lib = load!()
        :persistent_term.put(@cache, lib)
        lib

      lib ->
        lib
    end
  end

  defp load! do
    case load(Application.app_dir(:factory, "priv/design-library")) do
      {:ok, lib} -> lib
      {:error, message} -> raise ArgumentError, "design library: " <> message
    end
  end

  # -- tables -------------------------------------------------------------------------------

  defp read_table(dir, file, columns, build) do
    with {:ok, content} <- read(dir, file),
         {:ok, [{_line, header} | rows]} <- prefix(csv_rows(content), file),
         :ok <- check_columns(header, columns, file),
         {:ok, records} <- records(rows, header, file) do
      records |> Enum.map(build) |> unique_sorted(file)
    else
      {:ok, []} -> {:error, "#{file}: empty"}
      error -> error
    end
  end

  defp check_columns(header, columns, file) do
    case columns -- header do
      [] -> :ok
      missing -> {:error, "#{file}: missing columns #{Enum.join(missing, ", ")}"}
    end
  end

  defp records(rows, header, file) do
    width = length(header)

    Enum.reduce_while(rows, {:ok, []}, fn {line, fields}, {:ok, acc} ->
      if length(fields) == width do
        {:cont, {:ok, [Enum.zip(header, fields) | acc]}}
      else
        message = "#{file}: line #{line} has #{length(fields)} fields, the header has #{width}"
        {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp unique_sorted(items, file) do
    sorted = Enum.sort_by(items, & &1.id)

    case sorted |> Enum.map(& &1.id) |> duplicates() do
      [] -> {:ok, sorted}
      ids -> {:error, "#{file}: repeated ids #{Enum.join(ids, ", ")}"}
    end
  end

  defp duplicates(ids), do: ids |> Enum.frequencies() |> Enum.filter(&(elem(&1, 1) > 1)) |> keys()

  defp keys(pairs), do: pairs |> Enum.map(&elem(&1, 0)) |> Enum.sort()

  defp style(fields) do
    row = Map.new(fields)

    shown =
      Enum.reject(fields, fn {column, value} -> column in @internal_columns or value == "" end)

    %{
      id: row["Style ID"],
      name: row["Style Category"],
      category: row["Type"],
      status: row["Status"],
      keywords: row["Keywords"],
      best_for: row["Best For"],
      fields: shown,
      text: Enum.map_join(shown, "\n", fn {column, value} -> "- **#{column}:** #{value}" end),
      words: words(row["Keywords"] <> " " <> row["Best For"])
    }
  end

  defp pairing(fields) do
    row = Map.new(fields)

    %{
      id: slug(row["Font Pairing Name"]),
      name: row["Font Pairing Name"],
      category: row["Category"],
      heading_font: row["Heading Font"],
      body_font: row["Body Font"],
      mood: row["Mood/Style Keywords"],
      best_for: row["Best For"],
      google_fonts_url: row["Google Fonts URL"]
    }
  end

  defp palette(fields) do
    row = Map.new(fields)
    roles = for {column, value} <- fields, column not in @palette_meta, do: {slug(column), value}

    %{
      id: slug(row["Product Type"]),
      name: row["Product Type"],
      colors: Map.new(roles),
      notes: Map.get(row, "Notes", "")
    }
  end

  # -- languages ----------------------------------------------------------------------------

  defp read_languages(dir) do
    case RawFile.ls(Path.join(dir, @languages)) do
      {:ok, ids} -> ids |> Enum.sort() |> collect(&language(dir, &1)) |> sorted_ok()
      {:error, reason} -> {:error, "#{@languages}/: #{inspect(reason)}"}
    end
  end

  defp sorted_ok({:ok, items}), do: {:ok, items}
  defp sorted_ok(error), do: error

  defp language(dir, id) do
    file = Path.join([@languages, id, "DESIGN.md"])

    with {:ok, content} <- read(dir, file),
         {:ok, header} <- prefix(parse_header(content), file),
         :ok <- check_header(header, file) do
      description = header["description"]

      {:ok,
       %{
         id: id,
         name: language_name(header["name"], id),
         category: "Design language",
         description: description,
         text: content,
         words: words(description)
       }}
    end
  end

  defp check_header(header, file) do
    missing =
      for key <- ["colors", "typography"], not non_empty_map?(header[key]), do: key

    missing =
      if non_empty_string?(header["description"]), do: missing, else: missing ++ ["description"]

    case missing do
      [] -> :ok
      keys -> {:error, "#{file}: the YAML header has no #{Enum.join(keys, ", ")}"}
    end
  end

  defp non_empty_map?(value), do: is_map(value) and map_size(value) > 0
  defp non_empty_string?(value), do: is_binary(value) and String.trim(value) != ""

  # "Apple-design-analysis", "Stripi-Inspired-design-analysis", "Mercury Analysis" -> the name.
  defp language_name(name, id) when is_binary(name) do
    case Regex.replace(~r/(-inspired)?(-design-analysis| analysis)$/i, String.trim(name), "") do
      "" -> id
      clean -> clean
    end
  end

  defp language_name(_name, id), do: id

  # -- presets ------------------------------------------------------------------------------

  defp index_presets(styles, languages) do
    entries =
      Enum.map(styles, &entry(&1, :style, &1.status == "deprecated")) ++
        Enum.map(languages, &entry(&1, :language, false))

    case entries |> Enum.map(& &1.preset.id) |> duplicates() do
      [] -> {:ok, Map.new(entries, &{&1.preset.id, &1})}
      ids -> {:error, "#{@styles} and #{@languages}/: ids used by both #{Enum.join(ids, ", ")}"}
    end
  end

  defp entry(item, kind, deprecated) do
    preset = %{id: item.id, kind: kind, name: item.name, category: item.category, text: item.text}
    %{preset: preset, words: item.words, deprecated: deprecated}
  end

  defp strip(items), do: Enum.map(items, &Map.drop(&1, [:words]))

  defp kind(%{description: _}), do: :language
  defp kind(_style), do: :style

  # One language and one style first (the best of each), then the best of what is left, one
  # per category.
  defp pick(ranked, 1), do: Enum.take(ranked, 1)

  defp pick(ranked, n) do
    seeds =
      [:language, :style]
      |> Enum.map(fn kind -> Enum.find(ranked, &(elem(&1, 1).kind == kind)) end)
      |> Enum.reject(&is_nil/1)

    Enum.reduce(ranked, Enum.reverse(seeds), fn candidate, picked ->
      if length(picked) < n and free?(candidate, picked), do: [candidate | picked], else: picked
    end)
  end

  defp free?({_score, preset}, picked) do
    not Enum.any?(picked, fn {_s, other} ->
      other.id == preset.id or other.category == preset.category
    end)
  end

  # -- words --------------------------------------------------------------------------------

  @doc false
  @spec words(String.t()) :: MapSet.t()
  def words(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^\p{L}\p{N}]+/u, trim: true)
    |> Enum.reject(&(&1 in @stopwords or String.length(&1) < 2))
    |> Enum.map(&stem/1)
    |> MapSet.new()
  end

  # Plural to singular, the one inflection that splits a request from a keyword most often
  # ("pieces"/"piece", "stores"/"store"); "ss" endings ("glass") stay.
  defp stem(word) do
    if String.length(word) > 3 and String.ends_with?(word, "s") and
         not String.ends_with?(word, "ss"),
       do: String.slice(word, 0..-2//1),
       else: word
  end

  # -- files --------------------------------------------------------------------------------

  defp read(dir, file) do
    case :file.read_file(Path.join(dir, file), [:raw]) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, "#{file}: cannot be read (#{inspect(reason)})"}
    end
  end

  defp prefix({:error, message}, file), do: {:error, "#{file}: #{message}"}
  defp prefix(ok, _file), do: ok

  defp collect(items, fun) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp slug(text) do
    text
    |> String.downcase()
    |> String.replace("&", " and ")
    |> String.replace(~r/[^\p{L}\p{N}]+/u, "-")
    |> String.trim("-")
  end

  defp strip_bom(<<0xEF, 0xBB, 0xBF, rest::binary>>), do: rest
  defp strip_bom(content), do: content

  # -- CSV ----------------------------------------------------------------------------------

  # Rows as `{line, fields}`, the line being where the row starts; blank lines are skipped.
  defp csv_rows(content), do: content |> strip_bom() |> field_start(1, 1, [], [])

  defp field_start(<<?", rest::binary>>, line, row_line, row, rows),
    do: quoted(rest, line, line, row_line, [], row, rows)

  defp field_start(bin, line, row_line, row, rows),
    do: unquoted(bin, line, row_line, [], row, rows)

  defp unquoted(<<?,, rest::binary>>, line, row_line, acc, row, rows),
    do: field_start(rest, line, row_line, [field(acc) | row], rows)

  defp unquoted(<<"\r\n", rest::binary>>, line, row_line, acc, row, rows),
    do: end_row(rest, line, row_line, [field(acc) | row], rows)

  defp unquoted(<<?\n, rest::binary>>, line, row_line, acc, row, rows),
    do: end_row(rest, line, row_line, [field(acc) | row], rows)

  defp unquoted(<<>>, line, row_line, acc, row, rows),
    do: end_row(<<>>, line, row_line, [field(acc) | row], rows)

  defp unquoted(<<?", _rest::binary>>, line, _row_line, _acc, _row, _rows),
    do: {:error, "line #{line}: a quote inside an unquoted field"}

  defp unquoted(<<char, rest::binary>>, line, row_line, acc, row, rows),
    do: unquoted(rest, line, row_line, [acc, char], row, rows)

  defp quoted(<<?", ?", rest::binary>>, line, start, row_line, acc, row, rows),
    do: quoted(rest, line, start, row_line, [acc, ?"], row, rows)

  defp quoted(<<?", rest::binary>>, line, _start, row_line, acc, row, rows),
    do: after_quote(rest, line, row_line, [field(acc) | row], rows)

  defp quoted(<<?\n, rest::binary>>, line, start, row_line, acc, row, rows),
    do: quoted(rest, line + 1, start, row_line, [acc, ?\n], row, rows)

  defp quoted(<<char, rest::binary>>, line, start, row_line, acc, row, rows),
    do: quoted(rest, line, start, row_line, [acc, char], row, rows)

  defp quoted(<<>>, _line, start, _row_line, _acc, _row, _rows),
    do: {:error, "line #{start}: a quoted field that never closes"}

  defp after_quote(<<?,, rest::binary>>, line, row_line, row, rows),
    do: field_start(rest, line, row_line, row, rows)

  defp after_quote(<<"\r\n", rest::binary>>, line, row_line, row, rows),
    do: end_row(rest, line, row_line, row, rows)

  defp after_quote(<<?\n, rest::binary>>, line, row_line, row, rows),
    do: end_row(rest, line, row_line, row, rows)

  defp after_quote(<<>>, line, row_line, row, rows), do: end_row(<<>>, line, row_line, row, rows)

  defp after_quote(_rest, line, _row_line, _row, _rows),
    do: {:error, "line #{line}: text after a closing quote"}

  defp end_row(rest, line, row_line, row, rows) do
    rows = if row == [""], do: rows, else: [{row_line, Enum.reverse(row)} | rows]

    case rest do
      <<>> -> {:ok, Enum.reverse(rows)}
      _ -> field_start(rest, line + 1, line + 1, [], rows)
    end
  end

  defp field(acc), do: IO.iodata_to_binary(acc)

  # -- YAML header --------------------------------------------------------------------------

  defp header_lines(lines) do
    case Enum.split_while(lines, &(&1 != "---")) do
      {_header, []} -> {:error, "the YAML header never closes (no second ---)"}
      {header, _body} -> header |> Enum.flat_map(&indented/1) |> mapping()
    end
  end

  # `{indent, text}` of the lines that carry something; comments and blank lines are dropped.
  defp indented(line) do
    text = String.trim_leading(line)

    if text == "" or String.starts_with?(text, "#"),
      do: [],
      else: [{String.length(line) - String.length(text), String.trim_trailing(text)}]
  end

  defp mapping([]), do: {:ok, %{}}

  defp mapping([{indent, _} | _] = lines) do
    lines
    |> entries(indent, [])
    |> collect(&entry_value/1)
    |> case do
      {:ok, pairs} -> {:ok, Map.new(pairs)}
      error -> error
    end
  end

  defp entries([], _indent, acc), do: Enum.reverse(acc)

  defp entries([{indent, text} | rest], indent, acc) do
    {children, rest} = Enum.split_while(rest, fn {child, _} -> child > indent end)
    entries(rest, indent, [{text, children} | acc])
  end

  defp entries([{_other, text} | rest], indent, acc),
    do: entries(rest, indent, [{text, []} | acc])

  defp entry_value({text, children}) do
    case Regex.run(~r/^("[^"]*"|'[^']*'|[^:]+):\s*(.*)$/, text) do
      [_, key, value] -> {:ok, {unquote_scalar(key), value(value, children)}}
      nil -> {:error, "a header line that is not key: value (#{text})"}
    end
  end

  defp value("", []), do: ""

  defp value("", children) do
    case mapping(children) do
      {:ok, map} -> map
      {:error, _} -> Enum.map(children, &elem(&1, 1))
    end
  end

  defp value("|" <> _, children), do: Enum.map_join(children, "\n", &elem(&1, 1))
  defp value(">" <> _, children), do: Enum.map_join(children, " ", &elem(&1, 1))
  defp value(scalar, _children), do: unquote_scalar(scalar)

  defp unquote_scalar(<<?", _::binary>> = text), do: text |> String.trim("\"")
  defp unquote_scalar(<<?', _::binary>> = text), do: text |> String.trim("'")
  defp unquote_scalar(text), do: String.trim(text)
end
