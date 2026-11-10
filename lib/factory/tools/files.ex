defmodule Factory.Tools.Files do
  @moduledoc """
  The agent's file tools: `read`, `write`, `edit`, `list` and `search`.

  All of them are confined to the project directory through `Factory.Tools.Confinement`;
  none has another way to reach the file system.

  The two WRITE tools receive the current task's `areas` and refuse any path outside them
  with `{:error, :outside_areas}` (via `Factory.Queue.Exclusion.allow?/2`). The `areas`
  argument is mandatory on purpose, so the rule cannot be skipped by omission; an empty list
  explicitly allows any path.

  `edit` is an EXACT replacement: it refuses when the target appears zero times (the agent was
  looking at another version of the file) or more than once (it does not know which one will
  change).
  """

  alias Factory.Queue.Exclusion
  alias Factory.Tools.Confinement

  @max_size 2_000_000

  # What is not the project's own work: `list` and `search` skip these directories (at any
  # depth) unless the pattern names one. Declared here, in one place.
  @ignored_dirs ~w(_build deps node_modules .venv venv dist build target __pycache__
                   .pytest_cache .next coverage)

  @max_listed 400
  @max_line 240
  @binary_probe 8_192
  @window_lines 800
  @window_bytes 60_000

  @typedoc "Named error."
  @type error ::
          Confinement.reason()
          | Exclusion.reason()
          | {:outside_areas, [Path.t()]}
          | :file_missing
          | :file_too_large
          | :target_missing
          | {:target_ambiguous, pos_integer()}
          | {:binary_file, non_neg_integer()}
          | :not_a_file

  @doc """
  Reads a project file.

  Without options it returns the whole file when it has up to #{@window_lines} lines and
  #{@window_bytes} bytes; larger files come back as the first window, ending with a line that
  says how to ask for the next one. `offset:` (1-based first line) and `limit:` (lines) read
  any window. A binary file is refused with `{:binary_file, size}`.
  """
  @spec read(Path.t(), Path.t(), keyword()) :: {:ok, String.t()} | {:error, error()}
  def read(root, path, opts \\ []) do
    with {:ok, content} <- read_whole(root, path) do
      {:ok, window(content, opts[:offset], opts[:limit])}
    end
  end

  defp read_whole(root, path) do
    with {:ok, absolute} <- Confinement.resolve(root, path),
         {:ok, %{size: size, type: :regular}} <- stat(absolute),
         :ok <- fits?(size),
         {:ok, content} <- read_file(absolute) do
      if text?(content), do: {:ok, content}, else: {:error, {:binary_file, size}}
    else
      {:ok, %{type: _other}} -> {:error, :not_a_file}
      {:error, reason} -> {:error, reason}
    end
  end

  defp text?(content) do
    probe = binary_part(content, 0, min(byte_size(content), @binary_probe))
    not String.contains?(probe, <<0>>) and String.valid?(content)
  end

  defp window(content, nil, nil) do
    lines = lines(content)

    if length(lines) <= @window_lines and byte_size(content) <= @window_bytes,
      do: content,
      else: slice(lines, 1, @window_lines)
  end

  defp window(content, offset, limit),
    do: slice(lines(content), max(offset || 1, 1), max(limit || @window_lines, 1))

  # A final newline ends the last line; it does not start another one.
  defp lines(content) do
    case String.split(content, "\n") do
      parts when parts != [""] -> if List.last(parts) == "", do: Enum.drop(parts, -1), else: parts
      parts -> parts
    end
  end

  defp slice(lines, offset, limit) do
    total = length(lines)

    if offset > total do
      "[offset #{offset} is past the end: the file has #{total} lines]"
    else
      taken = lines |> Enum.drop(offset - 1) |> Enum.take(limit) |> within_bytes()
      last = offset + length(taken) - 1
      body = Enum.join(taken, "\n")

      if last < total,
        do:
          body <>
            "\n[lines #{offset}-#{last} of #{total}; call read again with offset: #{last + 1}]",
        else: body
    end
  end

  # At least one line always comes back, so a window of giant lines still advances.
  defp within_bytes([first | rest]) do
    {kept, _} =
      Enum.reduce_while(rest, {[first], byte_size(first)}, fn line, {acc, bytes} ->
        if bytes + byte_size(line) + 1 > @window_bytes,
          do: {:halt, {acc, bytes}},
          else: {:cont, {[line | acc], bytes + byte_size(line) + 1}}
      end)

    Enum.reverse(kept)
  end

  defp within_bytes([]), do: []

  @doc """
  Writes a project file, creating missing directories.

  Refuses with `{:error, :outside_areas}` when the task `areas` do not contain `path`. Empty
  `areas` allow any path.
  """
  @spec write(Path.t(), Path.t(), String.t(), [Factory.Tasks.Area.t()]) ::
          {:ok, Path.t()} | {:error, error()}
  def write(root, path, content, areas) do
    with {:ok, absolute} <- Confinement.resolve(root, path),
         :ok <- allow(areas, path) do
      File.mkdir_p!(Path.dirname(absolute))
      File.write!(absolute, content)
      {:ok, absolute}
    end
  end

  # The refusal carries the task's areas, so the model sees what it may write instead.
  defp allow(areas, path) do
    case Exclusion.allow?(areas, path) do
      :ok -> :ok
      {:error, :outside_areas} -> {:error, {:outside_areas, Enum.map(areas, & &1.path)}}
    end
  end

  @doc """
  Replaces ONE exact occurrence of `target` with `new`.

  Refuses with `:target_missing` when not found, `:target_ambiguous` when found more than
  once, and `{:error, :outside_areas}` when `path` is not in the task `areas`. Empty `areas`
  allow any path.
  """
  @spec edit(Path.t(), Path.t(), String.t(), String.t(), [Factory.Tasks.Area.t()]) ::
          {:ok, Path.t()} | {:error, error()}
  def edit(root, path, target, new, areas) do
    with {:ok, absolute} <- Confinement.resolve(root, path),
         :ok <- allow(areas, path),
         {:ok, content} <- read_whole(root, path),
         {:ok, replaced} <- replace(content, target, new) do
      File.write!(absolute, replaced)
      {:ok, absolute}
    end
  end

  @doc """
  Lists the project files matching the pattern, in deterministic order.

  Build and dependency directories are skipped unless the pattern names them (`deps/**`).
  At most #{@max_listed} paths come back; past that the last item is a sentence with the count
  left out. A pattern that climbs out of the root (`..`, a drive letter, a UNC prefix) is
  refused with `:outside_confinement`.
  """
  @spec list(Path.t(), String.t()) :: {:ok, [Path.t() | String.t()]} | {:error, error()}
  def list(root, pattern \\ "**/*") do
    with {:ok, files} <- scan(root, pattern) do
      {shown, rest} = Enum.split(files, @max_listed)
      # A symlink may point outside the root: only what resolves inside is named.
      shown = Enum.filter(shown, &match?({:ok, _}, Confinement.resolve(root, &1)))

      if rest == [],
        do: {:ok, shown},
        else:
          {:ok,
           shown ++
             [
               "truncated at #{@max_listed} paths (#{length(rest)} more not shown); narrow the pattern"
             ]}
    end
  end

  # Every matching file, no cap: `search` walks this, `list` caps it.
  defp scan(root, pattern) do
    with :ok <- safe_pattern(pattern),
         {:ok, absolute} <- Confinement.resolve(root, ".") do
      named = pattern |> segments() |> MapSet.new()

      files =
        absolute
        |> Path.join(pattern)
        |> String.replace("\\", "/")
        |> Path.wildcard()
        |> Enum.filter(&File.regular?/1)
        |> Enum.map(&relative(absolute, &1))
        |> Enum.reject(&ignored?(&1, named))
        |> Enum.sort()

      {:ok, files}
    end
  end

  defp segments(path), do: path |> String.replace("\\", "/") |> String.split("/")

  defp safe_pattern(pattern) do
    unsafe? =
      ".." in segments(pattern) or Regex.match?(~r/^[A-Za-z]:/, pattern) or
        String.starts_with?(pattern, ["//", "\\\\"])

    if unsafe?, do: {:error, :outside_confinement}, else: :ok
  end

  defp ignored?(relative, named) do
    relative
    |> segments()
    |> Enum.drop(-1)
    |> Enum.any?(&(&1 in @ignored_dirs and not MapSet.member?(named, &1)))
  end

  @doc """
  Searches for text in the project files. Returns `{path, line, text}`.

  The search is literal, not a regex, so a malformed pattern from the agent yields an empty
  result instead of an error. Binary files are skipped and each line is cut at #{@max_line}
  characters. When more matches exist than `:limit` (default 200) the last item is a sentence
  saying so.
  """
  @spec search(Path.t(), String.t(), keyword()) ::
          {:ok, [{Path.t(), pos_integer(), String.t()} | String.t()]} | {:error, error()}
  def search(root, text, opts \\ []) do
    pattern = Keyword.get(opts, :pattern, "**/*")
    limit = Keyword.get(opts, :limit, 200)

    with {:ok, files} <- scan(root, pattern) do
      found =
        files
        |> Stream.flat_map(&find_in_file(root, &1, text))
        |> Enum.take(limit + 1)

      if length(found) > limit,
        do:
          {:ok,
           Enum.take(found, limit) ++
             ["truncated at #{limit} matches; narrow the pattern or the path"]},
        else: {:ok, found}
    end
  end

  defp find_in_file(root, path, text) do
    case read_whole(root, path) do
      {:ok, content} ->
        content
        |> String.split("\n")
        |> Enum.with_index(1)
        |> Enum.filter(fn {line, _} -> String.contains?(line, text) end)
        |> Enum.map(fn {line, number} -> {path, number, cut(String.trim(line))} end)

      _ ->
        []
    end
  end

  defp cut(line) do
    if String.length(line) > @max_line,
      do: String.slice(line, 0, @max_line) <> " [...]",
      else: line
  end

  defp replace(content, target, new) do
    case occurrences(content, target) do
      0 -> {:error, :target_missing}
      1 -> {:ok, String.replace(content, target, new)}
      count -> {:error, {:target_ambiguous, count}}
    end
  end

  defp occurrences(content, target) do
    content |> String.split(target) |> length() |> Kernel.-(1)
  end

  # Any file-system error (POSIX reason) is reported as `:file_missing`.
  defp stat(absolute) do
    case File.stat(absolute) do
      {:ok, stat} -> {:ok, stat}
      {:error, _posix} -> {:error, :file_missing}
    end
  end

  defp read_file(absolute) do
    case File.read(absolute) do
      {:ok, content} -> {:ok, content}
      {:error, _posix} -> {:error, :file_missing}
    end
  end

  # Size cap: a 50 MB file read into an agent's context overflows the window at full cost.
  defp fits?(size) when size > @max_size, do: {:error, :file_too_large}
  defp fits?(_size), do: :ok

  defp relative(root, absolute) do
    absolute
    |> String.replace("\\", "/")
    |> String.replace_prefix(String.replace(root, "\\", "/") <> "/", "")
  end
end
