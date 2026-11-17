defmodule Factory.Index.CodeMap do
  @moduledoc """
  The dense project index: file tree, public symbols and the purpose of each one.

  Agents read it first and only open in full the files they are going to change, which keeps
  the context per dispatch small at zero model cost.

  Extraction uses the AST (`Code.string_to_quoted/2`), never regexes: a regex gets wrong `def`
  inside strings, guards, multi-line heads and `defdelegate`, and an index that lies about what
  exists is worse than none.

  A project with no Elixir module (Node, Python, Go, Rust) gets its symbols by line pattern
  instead (`Factory.Index.CodeMap.Sources`, FAB-303.3); an Elixir project's map does not change.

  The output has NO volatile header — no date, hash or counter. Two generations over the same
  tree produce identical bytes, so the map can sit in a cached prompt prefix.
  """

  alias Factory.Index.CodeMap.Sources
  alias Factory.Index.RawWildcard
  alias Factory.Management.Paths
  alias Factory.Tools.Command
  alias Factory.Tools.Files

  @typedoc "A public symbol of a module."
  @type symbol :: %{
          name: atom(),
          arity: non_neg_integer(),
          type: :function | :macro,
          doc: String.t() | nil
        }

  @typedoc "A module found in the tree."
  @type module_entry :: %{
          name: String.t(),
          file: Path.t(),
          doc: String.t() | nil,
          symbols: [symbol()]
        }

  @doc """
  Walks the sources and returns the public modules, sorted by module name.

  `Path.wildcard/1` does not promise a stable order across machines, so the result is sorted.
  The walk and the reads are raw (`Factory.Index.RawWildcard`): every dispatch extracts the map,
  and through `file_server_2` its calls queued behind every other test and agent (FAB-503.5).
  """
  @spec extract(keyword()) :: [module_entry()]
  def extract(opts \\ []) do
    root = root(opts)
    patterns = Keyword.get(opts, :patterns, ["lib/**/*.ex"])

    patterns
    |> Enum.flat_map(&RawWildcard.wildcard(Path.join(root, &1)))
    |> Enum.uniq()
    |> Enum.flat_map(&file_modules(&1, root))
    |> Enum.sort_by(& &1.name)
  end

  # On Windows `Path.wildcard/1` returns `[]` for a pattern containing `\`, even when the
  # files exist, which silently produced an empty map for absolute roots.
  defp root(opts) do
    opts
    |> Keyword.get(:root, ".")
    |> String.replace("\\", "/")
  end

  defp file_modules(path, root) do
    relative = path |> Path.relative_to(root) |> String.replace("\\", "/")

    case path |> read!() |> Code.string_to_quoted() do
      {:ok, ast} -> ast |> defmodules() |> Enum.map(&describe(&1, relative))
      {:error, _} -> []
    end
  end

  # `File.read!/1` with `[:raw]`: the same bytes and the same `File.Error`, off `file_server_2`.
  defp read!(path) do
    case :file.read_file(path, [:raw]) do
      {:ok, content} -> content
      {:error, reason} -> raise File.Error, reason: reason, action: "read file", path: path
    end
  end

  # Nested modules are included: they are as public as any other.
  defp defmodules(ast) do
    {_, found} =
      Macro.prewalk(ast, [], fn
        {:defmodule, _, [alias_, [do: body]]} = node, acc ->
          {node, [{module_name(alias_), body} | acc]}

        node, acc ->
          {node, acc}
      end)

    Enum.reverse(found)
  end

  defp module_name({:__aliases__, _, parts}), do: Enum.map_join(parts, ".", &to_string/1)
  defp module_name(other), do: Macro.to_string(other)

  defp describe({name, body}, file) do
    %{
      name: name,
      file: file,
      doc: moduledoc(body),
      symbols: symbols(body)
    }
  end

  # `@moduledoc false` marks the module as internal, and it is left out of the map.
  defp moduledoc(body) do
    body
    |> attributes(:moduledoc)
    |> List.first()
    |> first_line()
  end

  @doc false
  def public?(%{doc: :private}), do: false
  def public?(_), do: true

  defp symbols(body) do
    {_, found} =
      Macro.prewalk(body, [], fn
        {:@, _, [{:doc, _, [value]}]} = node, acc ->
          {node, [{:doc, value} | acc]}

        # A nested module is its own entry of the map: its functions are not the parent's.
        {:defmodule, _, _}, acc ->
          {:__nested_module__, acc}

        {definer, _, [head | _]} = node, acc when definer in [:def, :defmacro] ->
          {node, [{:symbol, definer, head} | acc]}

        node, acc ->
          {node, acc}
      end)

    found
    |> Enum.reverse()
    |> build_symbols()
    |> Enum.uniq_by(&{&1.name, &1.arity})
    |> Enum.sort_by(&{to_string(&1.name), &1.arity})
  end

  # A function's `@doc` comes BEFORE it in the AST: keep the last `@doc` seen and spend it on
  # the next `def`. `@doc false` marks an internal function, which is dropped.
  defp build_symbols(nodes) do
    {symbols, _} =
      Enum.reduce(nodes, {[], nil}, fn
        {:doc, value}, {acc, _} ->
          {acc, value}

        {:symbol, definer, head}, {acc, doc} ->
          case signature(head) do
            nil -> {acc, nil}
            {name, arity} when doc == false -> {discard(acc, name, arity), nil}
            {name, arity} -> {[new_symbol(name, arity, definer, doc) | acc], nil}
          end
      end)

    Enum.reverse(symbols)
  end

  defp discard(acc, _name, _arity), do: acc

  defp new_symbol(name, arity, definer, doc) do
    %{
      name: name,
      arity: arity,
      type: if(definer == :defmacro, do: :macro, else: :function),
      doc: first_line(doc)
    }
  end

  # `when` wraps the head in its own tuple; without unwrapping, a guarded function would
  # always get arity 2.
  defp signature({:when, _, [head | _]}), do: signature(head)

  defp signature({name, _, args}) when is_atom(name) and is_list(args) do
    {name, length(args)}
  end

  defp signature({name, _, nil}) when is_atom(name), do: {name, 0}
  defp signature(_), do: nil

  defp attributes(body, key) do
    {_, values} =
      Macro.prewalk(body, [], fn
        {:defmodule, _, _}, acc -> {:__nested_module__, acc}
        {:@, _, [{^key, _, [value]}]} = node, acc -> {node, [value | acc]}
        node, acc -> {node, acc}
      end)

    Enum.reverse(values)
  end

  defp first_line(nil), do: nil
  defp first_line(false), do: :private

  defp first_line(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.find(&(&1 != ""))
  end

  defp first_line({:__block__, _, [text]}), do: first_line(text)
  defp first_line(_), do: nil

  @doc "The byte budget of the map inside a prompt (config `:code_map_budget_bytes`, default 24 000)."
  @spec default_budget() :: non_neg_integer() | nil
  def default_budget, do: Application.get_env(:factory, :code_map_budget_bytes, 24_000)

  @doc """
  Renders the map as markdown, with no date, hash or counter: if the tree did not change,
  the bytes do not change.
  """
  @spec render([module_entry()], keyword()) :: String.t()
  def render(modules, opts \\ []) do
    root = Keyword.get(opts, :root)

    if modules == [] and is_binary(root) do
      render_files(project_files(root), opts)
    else
      render_modules(modules, opts)
    end
  end

  defp render_modules(modules, opts) do
    public = Enum.reject(modules, &(&1.doc == :private))
    full = assemble(public, public)

    case Keyword.get(opts, :budget) do
      budget when is_integer(budget) and byte_size(full) > budget ->
        budgeted(public, budget, opts)

      _ ->
        full
    end
  end

  defp assemble(tree_modules, shown, omitted_line \\ "") do
    frame(tree(tree_modules), shown, omitted_line, shared_files(tree_modules))
  end

  defp frame(tree_text, shown, omitted_line, shared \\ []) do
    framed(tree_text, "\n## Modules\n", Enum.map(shown, &render_module(&1, shared)), omitted_line)
  end

  defp framed(tree_text, heading, body, omitted_line) do
    [
      "# MAP — dense project index\n",
      "\nGENERATED by `mix factory.map`. Do not edit by hand.\n",
      "\nWhat EXISTS and where. The `GUIDE.md` next to it says HOW IT IS DONE.\n",
      "\n## Tree\n\n",
      tree_text,
      heading,
      body,
      omitted_line
    ]
    |> IO.iodata_to_binary()
  end

  # A project with no Elixir module: the file tree, plus the symbols of the JS/TS, Python, Go
  # and Rust files when there are any (a deck or a document has none: the tree is the whole map).
  defp render_files(files, opts) do
    case Sources.collect(root(opts), files) do
      [] -> render_tree(files, opts)
      sources -> render_sources(files, sources, opts)
    end
  end

  # Over the budget the focus files and their directories come first and the rest is cut, said
  # in one line, in path order so the same input gives the same bytes.
  defp render_tree(files, opts) do
    full = frame(files_tree(files), [], "")

    case Keyword.get(opts, :budget) do
      budget when is_integer(budget) and byte_size(full) > budget ->
        budgeted_files(files, budget, opts)

      _ ->
        full
    end
  end

  defp budgeted_files(files, budget, opts) do
    focus = opts |> Keyword.get(:focus, []) |> Enum.map(&normalize_path/1)
    priorities = file_priorities(files, focus, opts)
    reserved = byte_size(files_omitted_line(length(files)))
    base = byte_size(frame("", [], "")) + reserved

    {kept, _} =
      files
      |> Enum.sort_by(&{Map.fetch!(priorities, &1), &1})
      |> Enum.reduce({[], base}, fn file, {kept, used} ->
        size = byte_size(file_line(file))
        if used + size <= budget, do: {[file | kept], used + size}, else: {kept, used}
      end)

    cut = length(files) - length(kept)
    omitted = if cut > 0, do: files_omitted_line(cut), else: ""

    frame(files_tree(Enum.sort(kept)), [], omitted)
  end

  defp files_omitted_line(count), do: "\n[#{count} more files not listed; use list]\n"

  defp files_tree(files), do: Enum.map_join(files, "", &file_line/1)

  defp file_line(file), do: "- `#{file}`\n"

  defp render_sources(files, sources, opts) do
    full = sources_frame(files, sources, "")

    case Keyword.get(opts, :budget) do
      budget when is_integer(budget) and byte_size(full) > budget ->
        budgeted_sources(files, sources, budget, opts)

      _ ->
        full
    end
  end

  defp sources_frame(tree_files, sources, omitted_line) do
    body = Enum.map(sources, &render_source/1)
    framed(files_tree(tree_files), "\n## Symbols\n", body, omitted_line)
  end

  # Over the budget, by priority (the four ranks of the module map): within a rank the tree lines
  # first, then the symbol blocks, each kept while it fits. What is kept goes back in path order,
  # so the same input gives the same bytes whatever the focus.
  defp budgeted_sources(files, sources, budget, opts) do
    focus = opts |> Keyword.get(:focus, []) |> Enum.map(&normalize_path/1)
    priorities = file_priorities(files, focus, opts)
    reserved = byte_size(files_omitted_line(length(files)) <> omitted_line(length(sources)))
    base = byte_size(sources_frame([], [], "")) + reserved

    units =
      Enum.map(
        files,
        &{{Map.fetch!(priorities, &1), 0, &1}, {:tree, &1}, byte_size(file_line(&1))}
      ) ++
        Enum.map(sources, fn source ->
          rank = Map.fetch!(priorities, source.file)
          {{rank, 1, source.file}, {:block, source}, byte_size(render_source(source))}
        end)

    {kept, _} =
      units
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({[], base}, fn {_, unit, size}, {kept, used} ->
        if used + size <= budget, do: {[unit | kept], used + size}, else: {kept, used}
      end)

    tree = Enum.sort(for {:tree, file} <- kept, do: file)
    shown = Enum.sort_by(for({:block, source} <- kept, do: source), & &1.file)

    sources_frame(
      tree,
      shown,
      cut_lines(length(files) - length(tree), length(sources) - length(shown))
    )
  end

  defp cut_lines(files, blocks) do
    if(files > 0, do: files_omitted_line(files), else: "") <>
      if blocks > 0, do: omitted_line(blocks), else: ""
  end

  defp file_priorities(files, focus, opts) do
    files
    |> Enum.map(&%{file: &1})
    |> priorities(focus, &Sources.cited(root(opts), &1, files))
  end

  defp render_source(%{file: file, symbols: symbols}) do
    "\n### `#{file}`\n\n" <> Enum.map_join(symbols, "", &render_source_symbol/1)
  end

  defp render_source_symbol(symbol) do
    mark = if symbol.kind == :component, do: " (component)", else: ""
    purpose = if symbol.purpose, do: " — #{symbol.purpose}", else: ""

    "- #{code(symbol.signature)}#{mark}#{purpose}\n"
  end

  # A signature holding a backtick (a template literal) needs a longer fence to stay inline code.
  defp code(text) do
    if String.contains?(text, "`"), do: "`` #{text} ``", else: "`#{text}`"
  end

  # What git tracks or could track (the project's own `.gitignore` decides), else a plain walk;
  # in both, minus the directories `Factory.Tools.Files` never lists and the factory's own.
  defp project_files(root) do
    root = String.replace(root, "\\", "/")

    root
    |> listed_files()
    |> Enum.map(&String.replace(&1, "\\", "/"))
    |> Enum.reject(&(skipped?(&1) or Sources.excluded?(&1)))
    |> Enum.sort()
  end

  # Through `Command`, not `System.cmd/3`: on Windows, under load, `System.cmd` returned an EMPTY
  # output with exit code 0 (the pipe closed before its last bytes were read; FAB-503.5), and an
  # empty listing is a map with no files. `Command` reads the output from a file there.
  defp listed_files(root) do
    with true <- File.dir?(Path.join(root, ".git"), [:raw]),
         {:ok, %{code: 0, stdout: out}} <-
           Command.run(root, "git", ["ls-files", "--cached", "--others", "--exclude-standard"]) do
      out
      |> String.split("\n", trim: true)
      |> Enum.filter(&File.regular?(Path.join(root, &1), [:raw]))
    else
      _ ->
        root
        |> Path.join("**/*")
        |> RawWildcard.wildcard(skip: Files.ignored_dirs())
        |> Enum.filter(&File.regular?(&1, [:raw]))
        |> Enum.map(&Path.relative_to(&1, root))
    end
  rescue
    ErlangError -> []
  end

  defp skipped?(relative) do
    [first | _] = segments = String.split(relative, "/")
    first == "_management" or Enum.any?(Enum.drop(segments, -1), &(&1 in Files.ignored_dirs()))
  end

  # Over the budget: the tree stays whole; symbol blocks enter by file priority until the budget
  # is spent. The result goes back in module-name order, so the same input gives the same bytes.
  defp budgeted(public, budget, opts) do
    focus = opts |> Keyword.get(:focus, []) |> Enum.map(&normalize_path/1)
    by_file = Enum.group_by(public, & &1.file)
    priorities = priorities(public, focus, &cited_names(&1, public, opts))
    total_files = map_size(by_file)
    shared = shared_files(public)

    reserved = byte_size(omitted_line(total_files))
    base = byte_size(assemble(public, [])) + reserved

    {kept, _} =
      by_file
      |> Enum.sort_by(fn {file, _} -> {Map.fetch!(priorities, file), file} end)
      |> Enum.reduce({[], base}, fn {file, mods}, {kept, used} ->
        size = mods |> Enum.map(&byte_size(render_module(&1, shared))) |> Enum.sum()
        if used + size <= budget, do: {[file | kept], used + size}, else: {kept, used}
      end)

    shown = Enum.filter(public, &(&1.file in kept))
    cut = total_files - length(kept)

    assemble(public, shown, if(cut > 0, do: omitted_line(cut), else: ""))
  end

  defp omitted_line(count), do: "\n[symbols of #{count} more files omitted; use search/read]\n"

  defp normalize_path(path), do: path |> String.replace("\\", "/") |> String.trim_leading("./")

  # 0: the task's areas; 1: same directory as an area; 2: cited by a 0 file (`cited_of` gets
  # the focused files: for Elixir, module names found in their text; otherwise their relative
  # imports and the tsconfig/jsconfig aliases, resolved to project files); 3: the rest.
  defp priorities(public, focus, cited_of) do
    files = public |> Enum.map(& &1.file) |> Enum.uniq()
    focused = Enum.filter(files, &in_focus?(&1, focus))
    dirs = focus |> Enum.map(&area_dir/1) |> MapSet.new()
    cited = cited_of.(focused)

    Map.new(files, fn file ->
      rank =
        cond do
          file in focused -> 0
          Path.dirname(file) in dirs -> 1
          file in cited -> 2
          true -> 3
        end

      {file, rank}
    end)
  end

  defp in_focus?(file, focus), do: Enum.any?(focus, &area_match?(file, &1))

  defp area_match?(file, area) do
    file == area or (String.ends_with?(area, "/") and String.starts_with?(file, area))
  end

  defp area_dir(area) do
    if String.ends_with?(area, "/"), do: String.trim_trailing(area, "/"), else: Path.dirname(area)
  end

  # Files that define a module whose name appears in the text of any focused file.
  defp cited_names([], _public, _opts), do: []

  defp cited_names(focused, public, opts) do
    root = root(opts)

    text =
      focused
      |> Enum.map(&:file.read_file(Path.join(root, &1), [:raw]))
      |> Enum.map_join("\n", fn
        {:ok, content} -> content
        _ -> ""
      end)

    mentioned = names_in(text)

    for %{name: name, file: file} <- public, MapSet.member?(mentioned, name), do: file
  end

  defp names_in(text) do
    ~r/[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)*/
    |> Regex.scan(text)
    |> List.flatten()
    |> MapSet.new()
  end

  defp tree(modules) do
    modules
    |> Enum.map(& &1.file)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.map_join("", &"- `#{&1}`\n")
  end

  # The files that define more than one module: only there does a module block repeat its path
  # (the tree already lists every file, and a file with one module needs no second mention).
  # A plain list of paths: an opaque `MapSet` crossing `frame/4` and `render_module/2` trips
  # Dialyzer, and the list stays short (only files with two or more modules).
  defp shared_files(modules) do
    modules
    |> Enum.frequencies_by(& &1.file)
    |> Enum.filter(fn {_file, count} -> count > 1 end)
    |> Enum.map(&elem(&1, 0))
  end

  defp render_module(module, shared) do
    purpose = if module.doc, do: " — #{module.doc}", else: ""

    where = if module.file in shared, do: "\n`#{module.file}`\n", else: ""
    head = "\n### `#{module.name}`#{purpose}\n#{where}"

    body =
      case module.symbols do
        [] -> "\n_no public symbols._\n"
        symbols -> "\n" <> Enum.map_join(symbols, "", &render_symbol/1)
      end

    head <> body
  end

  defp render_symbol(symbol) do
    mark = if symbol.type == :macro, do: " (macro)", else: ""
    purpose = if symbol.doc, do: " — #{symbol.doc}", else: ""

    "- `#{symbol.name}/#{symbol.arity}`#{mark}#{purpose}\n"
  end

  @doc "Generates the map and writes it to `_management/MAP.md`. Returns the path and size."
  @spec write(keyword()) :: {:ok, Path.t(), non_neg_integer()}
  def write(opts \\ []) do
    dest = Keyword.get(opts, :dest, Path.join(root(opts), Paths.map()))

    content = opts |> extract() |> render(root: root(opts))

    File.mkdir_p!(Path.dirname(dest))
    File.write!(dest, content)

    {:ok, dest, byte_size(content)}
  end
end
