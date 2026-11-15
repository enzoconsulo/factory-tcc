defmodule Factory.Profile do
  @moduledoc """
  A project's REAL profile, derived by code from what is already on disk - stack, proof
  command and conventions - with no model and no network (FAB-707.14).

  `derive/1` reads four sources, all of which exist for other reasons: the ecosystem markers
  (`mix.exs`, `package.json`, Python manifests), `_management/ci.json` (the proof command),
  `_management/GUIDE.md` (conventions) and `_management/MAP.md` (project size). A missing file
  leaves its field empty (`[]`/`nil`); nothing is invented.

  ## `block` is what goes into the dispatch - deterministic, no date, no hash

  `block` is plain text of at most 150 words, with nothing that changes between two reads of
  the SAME tree: `Factory.Dispatch` injects it as `<profile>...</profile>` at the end of the
  `:doctrine` band, BEFORE the `<knowledge>` block, and the prefix cache depends on byte
  stability. A project with no marker, no `ci.json`, no `GUIDE.md` and no `MAP.md` gets `""`.
  """

  alias Factory.Management.CiFile
  alias Factory.Management.Paths

  @type t :: %{
          stack: [String.t()],
          proof: String.t() | nil,
          conventions: [String.t()],
          block: String.t()
        }

  @word_limit 150
  @max_conventions 3
  @guide_sections ["already exists", "known pitfalls"]

  # A notebook stack by its dependency NAME (`jupyterlab`, `ipykernel`, `notebook`, `nbformat`),
  # not by the word anywhere in the file: a description that says "a notebook for X" is not one.
  @notebook_dependency ~r/(^|["'])\s*(jupyter\w*|ipykernel|notebook|nbformat)(?=\s*([=<>~!\[;,"']|$))/m

  @doc "Derives the profile of the project at `path`."
  @spec derive(Path.t()) :: t()
  def derive(path) do
    stack = stack(path)
    proof = proof(path)
    conventions = conventions(path)

    %{
      stack: stack,
      proof: proof,
      conventions: conventions,
      block: block(stack, proof, conventions)
    }
  end

  defp stack(path) do
    (elixir(path) ++ node_js(path) ++ python(path))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp elixir(path) do
    case read(Path.join(path, "mix.exs")) do
      {:ok, content} ->
        if String.contains?(content, ":phoenix"), do: ~w(elixir phoenix), else: ~w(elixir)

      {:error, _reason} ->
        []
    end
  end

  defp node_js(path) do
    case read(Path.join(path, "package.json")) do
      {:ok, content} ->
        ["node"]
        |> add_if(content, "\"react\"", "react")
        |> add_if(content, "\"typescript\"", "typescript")

      {:error, _reason} ->
        []
    end
  end

  defp python(path) do
    markers = ~w(pyproject.toml uv.lock requirements.txt)

    present = Enum.filter(markers, &File.exists?(Path.join(path, &1), [:raw]))

    if present == [], do: [], else: python_labels(path, present)
  end

  defp python_labels(path, present) do
    content = Enum.map_join(present, "\n", &read_downcased(Path.join(path, &1)))

    ["python"]
    |> add_if(content, "fastapi", "fastapi")
    |> add_if(content, "pytest", "pytest")
    |> add_if(content, "pandas", "pandas")
    |> add_if_match(content, @notebook_dependency, "jupyter")
    |> add_if(content, "python-pptx", "python-pptx")
    |> add_if(content, "python-pptx", "pptx")
  end

  defp add_if_match(labels, content, regex, label) do
    if Regex.match?(regex, content), do: labels ++ [label], else: labels
  end

  defp read_downcased(file) do
    case read(file) do
      {:ok, text} -> String.downcase(text)
      {:error, _reason} -> ""
    end
  end

  defp add_if(labels, content, needle, label) do
    if String.contains?(content, needle), do: labels ++ [label], else: labels
  end

  # Through the one reader of `ci.json` (FAB-407.16): a file that breaks the schema is read as
  # absent (and logged), never decoded here with a tolerance of its own.
  defp proof(path) do
    case CiFile.load(path) do
      nil -> nil
      ci -> proof_command(ci)
    end
  end

  defp proof_command(ci) do
    tests = with %{"command" => command} <- CiFile.stage(ci, "tests"), do: command
    full = Enum.find(CiFile.includes_suite(ci), &String.contains?(&1, "--fast"))

    case {tests, full} do
      {nil, _full} -> nil
      {tests, nil} -> tests
      {tests, full} -> "#{tests} (full battery: #{full})"
    end
  end

  defp conventions(path) do
    (guide_titles(path) ++ List.wrap(module_count(path)))
    |> Enum.take(@max_conventions)
  end

  defp guide_titles(path) do
    case read(Path.join(path, Paths.guide())) do
      {:ok, content} ->
        headings =
          content
          |> String.split("\n")
          |> Enum.filter(&String.starts_with?(&1, "#"))
          |> Enum.map(&String.downcase/1)

        @guide_sections
        |> Enum.filter(fn title -> Enum.any?(headings, &String.contains?(&1, title)) end)
        |> Enum.map(&"GUIDE.md has the section \"#{&1}\"")

      {:error, _reason} ->
        []
    end
  end

  defp module_count(path) do
    case read(Path.join(path, Paths.map())) do
      {:ok, content} ->
        count = content |> String.split("\n") |> Enum.count(&String.starts_with?(&1, "### `"))
        "MAP.md indexes #{count} modules"

      {:error, _reason} ->
        nil
    end
  end

  # `File.read/1`, raw (FAB-503.5): the profile is derived per dispatch, a handful of probes per
  # project that would otherwise each queue on `file_server_2`.
  defp read(file), do: :file.read_file(file, [:raw])

  defp block([], nil, []), do: ""

  defp block(stack, proof, conventions) do
    [
      "stack: #{join(stack, "none detected", ", ")}",
      "proof: #{proof || "none declared"}",
      "conventions: #{join(conventions, "none read", "; ")}"
    ]
    |> Enum.join("\n")
    |> limit_words(@word_limit)
  end

  defp join([], empty, _separator), do: empty
  defp join(list, _empty, separator), do: Enum.join(list, separator)

  defp limit_words(text, limit) do
    words = String.split(text)
    if length(words) > limit, do: words |> Enum.take(limit) |> Enum.join(" "), else: text
  end
end
