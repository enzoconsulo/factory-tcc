defmodule Factory.Publishing.Git do
  @moduledoc """
  Commits a task's `areas` PLUS its markdown file — never the whole tree.

  Before adding anything it asks git what changed in the whole tree and REFUSES when anything
  lies outside the declared paths, returning the list so the caller can decide (add it to
  `areas`, discard, investigate). Nothing is committed silently; there is no `git add -A`.

  **A manifest in the `paths` brings its lockfile** (see `@lockfiles`): running the project's own
  tests or installer rewrites the lockfile (`uv run pytest` writes `uv.lock`), and that file is
  never in the task's `areas`. Without this rule the commit was refused as "changes outside the
  areas" for a file nobody chose to write. The companion counts as inside the areas, is
  committed, and is scanned for secrets like any other file; a lockfile whose manifest is NOT in
  the paths stays outside.

  Runs git through `Factory.Tools.Command`, which confines the working directory, kills the
  process tree if git hangs, and measures duration.
  """

  alias Factory.Tasks.AreaPath
  alias Factory.Tools.Command

  require Logger

  @type path :: String.t()

  # The ONE place that declares which lockfiles follow which manifest (same directory).
  @lockfiles %{
    "pyproject.toml" => ["uv.lock", "poetry.lock"],
    "package.json" => ["package-lock.json", "pnpm-lock.yaml", "yarn.lock"],
    "mix.exs" => ["mix.lock"],
    "Cargo.toml" => ["Cargo.lock"],
    "Gemfile" => ["Gemfile.lock"]
  }

  @doc "The manifest -> lockfiles table (the only declaration)."
  @spec lockfiles() :: %{path() => [path()]}
  def lockfiles, do: @lockfiles

  @doc """
  The lockfiles that accompany the manifests present in `paths`, in the manifest's directory.

  ## Examples

      iex> Factory.Publishing.Git.companions(["pyproject.toml", "app/package.json", "README.md"])
      ["uv.lock", "poetry.lock", "app/package-lock.json", "app/pnpm-lock.yaml", "app/yarn.lock"]
  """
  @spec companions([path()]) :: [path()]
  def companions(paths) do
    paths
    |> Enum.map(&normalize/1)
    |> Enum.flat_map(fn path ->
      dir = Path.dirname(path)

      @lockfiles
      |> Map.get(Path.basename(path), [])
      |> Enum.map(&if(dir == ".", do: &1, else: dir <> "/" <> &1))
    end)
    |> Enum.uniq()
  end

  @doc "The canonical commit message of a task: `T-NNN: title`."
  @spec message(String.t(), String.t()) :: String.t()
  def message(code, title), do: "#{code}: #{title}"

  @doc """
  The changed paths in the tree at `root` that are NOT in `paths`.

  Reads `git status --porcelain`: modified, added, removed and untracked files.
  """
  @spec changes_outside(Path.t(), [path()]) :: {:ok, [path()]} | {:error, term()}
  def changes_outside(root, paths) do
    with {:ok, changed} <- changed_paths(root) do
      allowed = Enum.map(paths ++ companions(paths), &normalize/1)
      {:ok, Enum.reject(changed, fn file -> Enum.any?(allowed, &AreaPath.covers?(&1, file)) end)}
    end
  end

  @doc """
  The changed paths in the tree at `root` that sit INSIDE `paths` (a path equal to one of them,
  or below one used as a directory): work in the declared areas that no commit holds yet.
  """
  @spec uncommitted(Path.t(), [path()]) :: {:ok, [path()]} | {:error, term()}
  def uncommitted(root, paths) do
    with {:ok, changed} <- changed_paths(root) do
      areas = Enum.map(paths, &normalize/1)
      {:ok, Enum.filter(changed, fn file -> Enum.any?(areas, &AreaPath.covers?(&1, file)) end)}
    end
  end

  # `-z`: records split by NUL, names as stored (no quotes, no octal escapes for non-ASCII).
  @status_flags ["--porcelain=v1", "-z", "--untracked-files=all"]

  # Every changed path in the whole tree, normalised, unique and sorted.
  defp changed_paths(root) do
    # `--untracked-files=all`: otherwise a brand-new directory collapses to "?? lib/", which
    # never matches a declared area.
    case Command.run(root, "git", ["status" | @status_flags]) do
      {:ok, %{code: 0, stdout: output}} ->
        changed =
          output
          |> status_paths()
          |> Enum.map(&normalize/1)
          |> Enum.uniq()
          |> Enum.sort()

        {:ok, changed}

      {:ok, result} ->
        {:error, {:git_failed, result}}

      error ->
        error
    end
  end

  @doc """
  Commits `paths` (the task's `areas` + its markdown) in `root` with `message`.

  **Refuses** when anything changed outside `paths`, returning
  `{:error, {:changes_outside_areas, list}}` without adding or committing anything.

  Only the paths that cover at least one changed path go to `git add` (R-N7, FAB-407.7): a
  declared path with nothing changed below it (never written, or ignored) has nothing to add,
  and handing it to git made `git add` refuse every path (`pathspec … did not match any files`),
  so the work that existed was not committed. A removed tracked file is a change and still
  goes. With no path left there is no `git add`, and `git commit` answers as it always did.

  `opts[:tolerate]` lists the areas of OTHER tasks of the project still in flight: a change
  inside one of them is the sibling builder's work in progress (same tree, no worktrees), so it
  neither refuses this commit nor enters it. Without it two parallel builders refused each
  other's commits until both exhausted their cycles (Q10b, p2 OFF: T-006 × T-008, 3 cycles each).

  Also **refuses** when the content about to be committed holds a secret
  (`Factory.Security.scan/1`), returning `{:error, {:secrets, findings}}` — each finding is
  `%{file, line, pattern}`, NEVER the secret's value — without adding or committing anything.
  """
  @spec commit(Path.t(), [path()], String.t(), keyword()) ::
          {:ok, %{output: String.t()}}
          | {:error, {:changes_outside_areas, [path()]}}
          | {:error, {:secrets, [%{file: path(), line: pos_integer(), pattern: atom()}]}}
          | {:error, term()}
  def commit(root, paths, message, opts \\ []) do
    tolerated = opts |> Keyword.get(:tolerate, []) |> Enum.map(&normalize/1)

    with {:ok, outside} <- changes_outside(root, paths),
         outside =
           Enum.reject(outside, fn file -> Enum.any?(tolerated, &AreaPath.covers?(&1, file)) end),
         :ok <- no_outside(outside),
         {:ok, changed} <- changed_paths(root),
         to_commit = paths ++ Enum.filter(companions(paths), &(&1 in changed)),
         :ok <- scan_secrets(root, to_commit) do
      add_and_commit(root, with_changes(to_commit, changed), message)
    end
  end

  defp with_changes(paths, changed),
    do: Enum.filter(paths, fn path -> Enum.any?(changed, &AreaPath.covers?(path, &1)) end)

  @doc """
  Of `paths`, those that hold no file in the latest commit (`HEAD`): neither the path itself
  nor anything below it. Returned in the order and spelling given.

  One `git ls-tree` process whose output grows with the number of paths, not of files: a tree
  asked by name prints its own entry, and one asked with a file below it is descended into, so a
  path is present when a line equals it or lies below it. Names are read as git stores them
  (`-z`, no quoting of non-ASCII).
  """
  @spec absent(Path.t(), [path()]) :: {:ok, [path()]} | {:error, term()}
  def absent(_root, []), do: {:ok, []}

  def absent(root, paths) do
    asked = Enum.map(paths, &normalize/1)

    case Command.run(root, "git", ["ls-tree", "--name-only", "-z", "HEAD", "--" | asked]) do
      {:ok, %{code: 0, stdout: output}} ->
        present = String.split(output, <<0>>, trim: true)

        {:ok,
         Enum.reject(paths, fn path ->
           Enum.any?(present, &AreaPath.covers?(normalize(path), &1))
         end)}

      {:ok, result} ->
        {:error, {:git_failed, result}}

      error ->
        error
    end
  end

  defp no_outside([]), do: :ok
  defp no_outside(outside), do: {:error, {:changes_outside_areas, outside}}

  # Scans only the files that CHANGED inside `paths` (directories expand through git status).
  # Deleted files have no content to leak.
  defp scan_secrets(root, paths) do
    case Command.run(
           root,
           "git",
           ["status" | @status_flags] ++ ["--" | paths]
         ) do
      {:ok, %{code: 0, stdout: output}} ->
        verdict(root, output)

      {:ok, result} ->
        {:error, {:git_failed, result}}

      error ->
        error
    end
  end

  defp verdict(root, status_output) do
    files =
      status_output
      |> status_paths()
      |> Enum.map(&normalize/1)
      |> Enum.uniq()
      |> Enum.flat_map(&read_file(root, &1))

    case Factory.Security.scan(files) do
      :ok -> :ok
      {:refused, findings} -> {:error, {:secrets, locate(findings, files)}}
    end
  end

  defp read_file(root, path) do
    case File.read(Path.join(root, path)) do
      {:ok, content} -> [{path, content}]
      _ -> []
    end
  end

  # Turns each finding into file:line + pattern, dropping the excerpt (the secret itself).
  defp locate(findings, files) do
    contents = Map.new(files)

    findings
    |> Enum.map(fn %{file: file, pattern: pattern, excerpt: excerpt} ->
      %{file: file, line: line_of(Map.get(contents, file, ""), excerpt), pattern: pattern}
    end)
    |> Enum.uniq()
  end

  defp line_of(content, excerpt) do
    case :binary.match(content, excerpt) do
      {position, _} ->
        content |> binary_part(0, position) |> String.split("\n") |> length()

      :nomatch ->
        1
    end
  end

  @default_max_bytes 24_000

  @doc """
  The committed diff of a task: its commits (subject starting with `"<code>: "`, the format of
  `message/2`), oldest first, and the stat and patch of the range they span, restricted to `paths`.

  `opts[:max_bytes]` (default #{@default_max_bytes}) caps the patch: above it the patch is cut at
  the boundary of a whole file (never inside a hunk), `truncated?` is `true` and `omitted` lists
  the files left out. No commit of the task gives the empty result.

  When another task's commit touched the same `paths` between the task's own, the range would
  show that code as the task's: the patch and the stat are then built commit by commit (only the
  task's own) and `foreign` lists the short hashes of the other commits. Otherwise `foreign` is `[]`.
  """
  @spec task_diff(Path.t(), String.t(), [path()], keyword()) ::
          {:ok,
           %{
             stat: String.t(),
             patch: String.t(),
             commits: [String.t()],
             truncated?: boolean(),
             omitted: [path()],
             foreign: [String.t()]
           }}
          | {:error, term()}
  def task_diff(root, code, paths, opts \\ []) do
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)

    with {:ok, commits} <- task_commits(root, code) do
      case commits do
        [] ->
          {:ok, %{stat: "", patch: "", commits: [], truncated?: false, omitted: [], foreign: []}}

        _ ->
          range_diff(root, commits, Enum.map(paths, &normalize/1), max_bytes)
      end
    end
  end

  defp task_commits(root, code) do
    prefix = code <> ": "
    pattern = "^" <> Regex.replace(~r/[.*\[\]\\^$]/, code, "\\\\\\0") <> ": "

    case Command.run(root, "git", ["log", "--format=%H %s", "--grep=" <> pattern, "--reverse"]) do
      {:ok, %{code: 0, stdout: output}} ->
        {:ok, commits_of_log(output, prefix)}

      {:ok, %{stdout: ""}} ->
        # `git log` fails on a repository with no commit at all: nothing to show.
        {:ok, []}

      {:ok, result} ->
        {:error, {:git_failed, result}}

      error ->
        error
    end
  end

  # The hashes of the `git log --format=%H %s` lines whose subject starts with `prefix`. A line
  # with no space (output cut short) is dropped with a warning instead of raising: the diff then
  # covers the whole commits it has (FAB-403.7).
  @doc false
  @spec commits_of_log(String.t(), String.t()) :: [String.t()]
  def commits_of_log(output, prefix) do
    output
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.flat_map(&hash_of_line(&1, String.split(&1, " ", parts: 2), prefix))
  end

  defp hash_of_line(_line, [hash, subject], prefix),
    do: if(String.starts_with?(subject, prefix), do: [hash], else: [])

  defp hash_of_line(line, _cut, _prefix) do
    Logger.warning("git: dropped a git log line with no subject: #{inspect(line)}")
    []
  end

  defp range_diff(root, commits, paths, max_bytes) do
    first = List.first(commits)
    last = List.last(commits)
    pathspec = if paths == [], do: [], else: ["--" | paths]

    with {:ok, base} <- base_of(root, first),
         {:ok, foreign} <- foreign_commits(root, base, last, commits, pathspec),
         {:ok, stat, patch} <- diff_text(root, base, last, commits, foreign, pathspec) do
      {patch, omitted} = cut(patch, max_bytes)

      {:ok,
       %{
         stat: String.trim_trailing(stat),
         patch: patch,
         commits: commits,
         truncated?: omitted != [],
         omitted: omitted,
         foreign: Enum.map(foreign, &String.slice(&1, 0, 7))
       }}
    end
  end

  # The commits in the range that touch `pathspec` and are NOT the task's: the range diff would
  # show their code as the task's.
  @empty_tree "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

  defp foreign_commits(root, base, last, commits, pathspec) do
    range = if base == @empty_tree, do: last, else: base <> ".." <> last

    case Command.run(root, "git", ["rev-list", "--reverse", range] ++ pathspec) do
      {:ok, %{code: 0, stdout: output}} ->
        {:ok, output |> String.split(~r/\s+/, trim: true) |> Enum.reject(&(&1 in commits))}

      {:ok, result} ->
        {:error, {:git_failed, result}}

      error ->
        error
    end
  end

  defp diff_text(root, base, last, _commits, [], pathspec) do
    with {:ok, stat} <- run_diff(root, ["--stat", base, last] ++ pathspec),
         {:ok, patch} <- run_diff(root, ["--unified=3", base, last] ++ pathspec) do
      {:ok, stat, patch}
    end
  end

  defp diff_text(root, _base, _last, commits, _foreign, pathspec) do
    Enum.reduce_while(commits, {:ok, [], []}, fn commit, {:ok, stats, patches} ->
      with {:ok, stat} <- run_show(root, ["--stat", "--format=%h %s", commit] ++ pathspec),
           {:ok, patch} <-
             run_show(
               root,
               ["--unified=3", "--format=commit %h %s", commit] ++ pathspec
             ) do
        {:cont, {:ok, [String.trim(stat) | stats], [patch_of_commit(patch) | patches]}}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, stats, patches} ->
        {:ok, stats |> Enum.reverse() |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n"),
         patches |> Enum.reverse() |> Enum.join()}

      error ->
        error
    end
  end

  # `git show` prints the `commit <hash> <subject>` line, a blank line and the patch; a commit
  # with no change inside the paths prints the line alone and contributes nothing.
  defp patch_of_commit(shown) do
    case String.split(shown, "\n", parts: 2) do
      [header, rest] ->
        if String.trim(rest) == "",
          do: "",
          else: header <> "\n" <> String.trim_leading(rest, "\n")

      _ ->
        ""
    end
  end

  defp run_show(root, args) do
    case Command.run(
           root,
           "git",
           ["-c", "core.quotepath=off", "show", "--no-color", "--no-ext-diff"] ++ args
         ) do
      {:ok, %{code: 0, stdout: output}} -> {:ok, output}
      {:ok, result} -> {:error, {:git_failed, result}}
      error -> error
    end
  end

  defp base_of(root, commit) do
    case Command.run(root, "git", ["rev-parse", "--verify", "--quiet", commit <> "^"]) do
      {:ok, %{code: 0, stdout: output}} -> {:ok, String.trim(output)}
      {:ok, %{code: 1}} -> empty_tree(root)
      {:ok, result} -> {:error, {:git_failed, result}}
      error -> error
    end
  end

  # The empty tree is the "parent" of a root commit. Git knows its hash but the object only
  # exists in the repository once written, so it is written from an empty file.
  defp empty_tree(root) do
    file = Command.temp_path("empty-tree", "")
    File.write!(file, "")

    try do
      case Command.run(root, "git", ["hash-object", "-t", "tree", "-w", file]) do
        {:ok, %{code: 0, stdout: output}} -> {:ok, String.trim(output)}
        {:ok, result} -> {:error, {:git_failed, result}}
        error -> error
      end
    after
      File.rm(file)
    end
  end

  defp run_diff(root, args) do
    case Command.run(
           root,
           "git",
           ["-c", "core.quotepath=off", "diff", "--no-color", "--no-ext-diff"] ++ args
         ) do
      {:ok, %{code: 0, stdout: output}} -> {:ok, output}
      {:ok, result} -> {:error, {:git_failed, result}}
      error -> error
    end
  end

  # Keeps whole files while they fit; the first file that does not fit, and every one after it,
  # is left out (a patch is never cut inside a hunk).
  defp cut(patch, max_bytes) when byte_size(patch) <= max_bytes, do: {patch, []}

  defp cut(patch, max_bytes) do
    files = patch |> then(&Regex.split(~r/(?=^diff --git )/m, &1, trim: true)) |> with_headers()

    {kept, _size, left_out} =
      Enum.reduce(files, {[], 0, []}, fn file, {kept, size, left_out} ->
        if left_out == [] and size + byte_size(file) <= max_bytes do
          {[file | kept], size + byte_size(file), left_out}
        else
          {kept, size, [file | left_out]}
        end
      end)

    {kept |> Enum.reverse() |> Enum.join(), left_out |> Enum.reverse() |> Enum.map(&file_name/1)}
  end

  # Per-commit patches carry a `commit <hash> <subject>` line before their first `diff --git`; the
  # split above leaves it at the end of the previous chunk (or alone). It belongs to the next one.
  defp with_headers(chunks) do
    {done, carry} =
      Enum.reduce(chunks, {[], ""}, fn chunk, {done, carry} ->
        chunk = carry <> chunk

        case Regex.run(
               ~r/(?:\A|(?<=\n))(commit [0-9a-f]+ [^\n]*\n)\z/,
               chunk,
               return: :index
             ) do
          [{at, _}, _] ->
            {head, header} = String.split_at(chunk, at)
            {if(head == "", do: done, else: [head | done]), header}

          _ ->
            {[chunk | done], ""}
        end
      end)

    Enum.reverse(done) ++ if(carry == "", do: [], else: [carry])
  end

  # The header is `diff --git a/x b/x`; a name with a trailing space, a quote or a backslash comes
  # as `diff --git "a/x" "b/x"`.
  defp file_name(chunk) do
    case Regex.run(~r/^diff --git (?:"a\/.+?"|a\/.+?) (?:"b\/(.+)"|b\/(.+))$/m, chunk) do
      [_, quoted] when quoted != "" -> quoted
      [_, "", plain] -> String.trim(plain)
      _ -> "?"
    end
  end

  @doc "The short hash of the latest commit in `root`."
  @spec hash(Path.t()) :: {:ok, String.t()} | {:error, term()}
  def hash(root) do
    case Command.run(root, "git", ["rev-parse", "--short", "HEAD"]) do
      {:ok, %{code: 0, stdout: output}} -> {:ok, String.trim(output)}
      {:ok, result} -> {:error, {:git_failed, result}}
      error -> error
    end
  end

  defp add_and_commit(root, paths, message) do
    with {:ok, %{code: 0}} <- add(root, paths),
         {:ok, %{code: 0, stdout: output}} <-
           Command.run(root, "git", ["commit", "-m", message]) do
      {:ok, %{output: output}}
    else
      {:ok, result} -> {:error, {:git_failed, result}}
      error -> error
    end
  end

  # No path left to add: `git commit` alone gives git's own answer ("nothing to commit").
  defp add(_root, []), do: {:ok, %{code: 0}}
  defp add(root, paths), do: Command.run(root, "git", ["add", "--"] ++ paths)

  # The paths of a `status --porcelain=v1 -z` output: "XY path" records split by NUL. A rename or
  # copy (R/C in X or Y) is followed by one more record, its source. Both ends count as changed.
  defp status_paths(output), do: output |> String.split(<<0>>, trim: true) |> collect_paths([])

  defp collect_paths([], acc), do: Enum.reverse(acc)

  defp collect_paths([<<x, y, " ", path::binary>>, source | rest], acc)
       when x in [?R, ?C] or y in [?R, ?C],
       do: collect_paths(rest, [source, path | acc])

  defp collect_paths([<<_x, _y, " ", path::binary>> | rest], acc),
    do: collect_paths(rest, [path | acc])

  defp collect_paths([_other | rest], acc), do: collect_paths(rest, acc)

  defp normalize(path), do: path |> String.trim() |> String.replace("\\", "/")
end
