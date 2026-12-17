defmodule Factory.Queue.Inheritance do
  @moduledoc """
  The work a replanned task inherits from its original, in `:worktree` (R-W3, FAB-407.5).

  The replan cancels the original; its work stays on `task/<origin>` (`Factory.Queue.Workspace`
  keeps a stopped task's unmerged branch), and the replanner writes the substitutes' criteria on
  top of what the original already did. A substitute born from the main alone would not find it
  (in `:shared` it leaked through the single tree and hid the defect). So the first builder of a
  substitute (`adopt/4`, under the project gate, on a tree with no work of its own yet) takes the
  original's work as ONE commit `<code>: ...` on top of the main, built as a 3-way replay: the
  original's files at the point it forked from the main, replayed onto the main. The work is what
  the original changed outside `_management/`, plus what it changed inside `_management/` within
  ITS areas (`Factory.Tasks.AreaPath`, the rule of the commit): a `_management/ci.json` the
  original was given to write is its work (FAB-407.17). The rest of `_management/` stays the
  main's: the system wrote there since (`conception/`, the roadmap's state), and that is not the
  original's work.

  It is adopted once: `refs/factory/inherited/<code>` keeps the original's tip it came from. A replay
  that conflicts with the main leaves the tree on the main, as it was, and `note/3` tells the builder
  where the original's work is. Every substitute of the original adopts that work less the files a
  sibling's areas claim and its own do not (R-Z29: they stay for that sibling; what no area claims,
  `orphans/4`, the replan gives to the last substitute, which waits for its siblings, R-Z54); the first one
  integrated takes the common part to the main, and the others' copy of it drops out of their
  rebase, leaving in their commit only what is theirs. From then
  on it is the ground the siblings stand on, not the work of the one that took it there: `subject/2`
  and `adopted?/2` are how `Factory.Queue.Integration.undo/3` tells that commit from the task's own.
  """

  alias Factory.Tasks.AreaPath
  alias Factory.Tools.Command

  @type result ::
          {:adopted, [Path.t()]}
          | {:apart, [Path.t()], [Path.t()]}
          | :nothing
          | {:error, term()}

  @typedoc """
  The original: its code, or its code and its areas (paths); `own` and `siblings` are the areas
  (paths) of the task that inherits and of the other substitutes of the same original.
  """
  @type origin ::
          String.t()
          | %{
              required(:code) => String.t(),
              optional(:areas) => [String.t()],
              optional(:own) => [String.t()],
              optional(:siblings) => [String.t()]
            }

  @management "_management/"
  @inherited "refs/factory/inherited/"
  @left_on " left on task/"
  @replanned " (replanned)"

  @doc "The subject of the commit that brings the work `origin` left into the branch of `code`."
  @spec subject(String.t(), String.t()) :: String.t()
  def subject(code, origin),
    do: code <> ": start from the work " <> origin <> @left_on <> origin <> @replanned

  @doc "Whether `text` is the subject `subject/2` writes for `code`, whatever the original."
  @spec subject?(String.t(), String.t()) :: boolean()
  def subject?(code, text) do
    case String.split(text, @left_on, parts: 2) do
      [_start, rest] -> text == subject(code, String.replace_suffix(rest, @replanned, ""))
      _ -> false
    end
  end

  @doc "Whether `code` adopted the work of its original (`adopt/4` keeps where it came from)."
  @spec adopted?(Path.t(), String.t()) :: boolean()
  def adopted?(root, code), do: match?({:ok, _}, rev(root, @inherited <> code))

  @doc """
  Brings the work `origin` left on `task/<origin>` into `tree` (the worktree of `code`, on
  `task/<code>`, already rebased onto the main of `root`). `origin` is the original's code, or
  `%{code: code, areas: paths}`: its areas say which `_management/` files are its work (a bare
  code has none). `own` and `siblings` (R-Z29): a file of the original that an area of `siblings`
  covers and none of `own` does stays on `task/<origin>` for that sibling; what no substitute
  claims comes along. Results:

    * `{:adopted, files}` — the tree has it (now, or since an earlier dispatch);
    * `{:apart, files, conflicted}` — the original left `files` but they are not in the tree: the
      replay conflicted on `conflicted` (the tree is back on the main), or (`conflicted == []`) the
      tree already holds this task's own work, committed or loose, and is left alone;
    * `:nothing` — no branch, or no work of the original the main does not have already;
    * `{:error, reason}` — git failed (the tree is put back where it was).
  """
  @spec adopt(Path.t(), Path.t(), String.t(), origin()) :: result()
  def adopt(root, tree, code, origin) when is_binary(origin),
    do: adopt(root, tree, code, %{code: origin, areas: []})

  def adopt(root, tree, code, %{code: origin} = from) do
    scope =
      Map.merge(%{areas: [], own: [], siblings: []}, Map.take(from, [:areas, :own, :siblings]))

    case rev(root, @inherited <> code) do
      {:ok, adopted} -> {:adopted, left_files(tree, adopted, scope)}
      :none -> from_branch(root, tree, code, origin, scope)
    end
  end

  defp from_branch(root, tree, code, origin, scope) do
    with {:ok, tip} <- rev(root, "refs/heads/task/" <> origin),
         {:ok, head} <- git(tree, ["rev-parse", "HEAD"]),
         {:ok, base} <- git(tree, ["merge-base", "HEAD", tip]),
         {:ok, files} <- changed(tree, base, tip, scope) do
      cond do
        files == [] ->
          :nothing

        not fresh?(root, tree) ->
          {:apart, files, []}

        true ->
          replay(%{root: root, tree: tree, code: code, origin: origin}, tip, head, base, files)
      end
    else
      :none -> :nothing
      {:error, _} = error -> error
    end
  end

  # The original's work (`files`, from `changed/4`), as one commit on the fork point, replayed onto
  # the main's head (`head`): the 3-way merge of a cherry-pick of the whole work.
  defp replay(at, tip, head, base, files) do
    message = subject(at.code, at.origin)

    with {:ok, _} <- git(at.tree, ["reset", "-q", "--hard", base]),
         {:ok, _} <- restore(at.tree, tip, files),
         {:ok, _} <- git(at.tree, ["commit", "-q", "-m", message]) do
      at.tree
      |> git(["rebase", "--onto", head, base])
      |> replayed(at, tip, head, files)
    else
      error -> put_back(at.tree, head, error)
    end
  end

  defp replayed({:ok, _}, at, tip, head, files) do
    case git(at.tree, ["rev-parse", "HEAD"]) do
      # Nothing left after the replay: the main has that work already.
      {:ok, ^head} ->
        :nothing

      {:ok, _adopted} ->
        with {:ok, _} <- git(at.root, ["update-ref", @inherited <> at.code, tip]),
             do: {:adopted, files}

      error ->
        put_back(at.tree, head, error)
    end
  end

  defp replayed({:error, {:git_failed, _}} = failure, at, _tip, head, files) do
    conflicted = git(at.tree, ["diff", "--name-only", "--diff-filter=U"])
    _ = git(at.tree, ["rebase", "--abort"])

    case conflicted do
      {:ok, out} when out != "" -> put_back(at.tree, head, {:apart, files, lines(out)})
      _ -> put_back(at.tree, head, failure)
    end
  end

  defp replayed(error, at, _tip, head, _files), do: put_back(at.tree, head, error)

  defp put_back(tree, head, result) do
    _ = git(tree, ["reset", "-q", "--hard", head])
    result
  end

  # No commit of its own beyond the main and nothing loose: the only state the replay may reset.
  defp fresh?(root, tree) do
    with {:ok, main} <- git(root, ["symbolic-ref", "--short", "HEAD"]),
         {:ok, "0"} <- git(tree, ["rev-list", "--count", main <> "..HEAD"]),
         {:ok, ""} <- git(tree, ["status", "--porcelain"]) do
      true
    else
      _ -> false
    end
  end

  # `files` as `tip` has them, in the index and the tree (one `tip` does not have is removed). The
  # list goes in a file, as it may not fit a command line, and each path is literal (no glob).
  defp restore(tree, tip, files) do
    list = Path.join(System.tmp_dir!(), "inherit-#{System.unique_integer([:positive])}.txt")
    File.write!(list, Enum.join(files, <<0>>))

    try do
      git(tree, [
        "--literal-pathspecs",
        "restore",
        "--source=" <> tip,
        "--staged",
        "--worktree",
        "--pathspec-from-file=" <> list,
        "--pathspec-file-nul"
      ])
    after
      File.rm(list)
    end
  end

  # What the original changed since it forked from the main: outside `_management/`, and inside it
  # within the original's `areas` (`scope.areas`); then, less what a sibling's areas claim and the
  # task's own do not. No rename detection: a renamed file is its old path (removed) and its new one.
  defp changed(tree, base, tip, scope) do
    args = ["-c", "core.quotePath=false", "diff", "--name-only", "--no-renames", base, tip]

    with {:ok, out} <- git(tree, args),
         do: {:ok, out |> lines() |> Enum.filter(&original_work?(&1, scope))}
  end

  defp original_work?(path, scope) do
    (not String.starts_with?(path, @management) or covered?(scope.areas, path)) and
      (covered?(scope.own, path) or not covered?(scope.siblings, path))
  end

  defp covered?(areas, path), do: Enum.any?(areas, &AreaPath.covers?(&1, path))

  defp left_files(tree, tip, scope) do
    with {:ok, base} <- git(tree, ["merge-base", "HEAD", tip]),
         {:ok, files} <- changed(tree, base, tip, scope) do
      files
    else
      _ -> []
    end
  end

  @doc """
  The files of the original's work that the areas of NO substitute cover (R-Z54): what `adopt/4`
  would hand to every substitute, the same list (`changed/4`), less what some substitute claims.
  `areas` are the original's (its `_management/` work), `claimed` the paths of every substitute's
  areas. Read on `root` (the main), from `task/<origin>`; no branch or no work gives `[]`.
  """
  @spec orphans(Path.t(), String.t(), [String.t()], [String.t()]) :: [Path.t()]
  def orphans(root, origin, areas, claimed) do
    scope = %{areas: areas, own: [], siblings: []}

    with {:ok, tip} <- rev(root, "refs/heads/task/" <> origin),
         {:ok, base} <- git(root, ["merge-base", "HEAD", tip]),
         {:ok, files} <- changed(root, base, tip, scope) do
      Enum.reject(files, &covered?(claimed, &1))
    else
      _ -> []
    end
  end

  @doc """
  Forgets that `code` adopted its original's work: its branch was put aside (`Workspace.restart/4`)
  and the new one, born from the main, no longer has it; the next builder tries again.
  """
  @spec forget(Path.t(), String.t()) :: :ok
  def forget(root, code) do
    _ = git(root, ["update-ref", "-d", @inherited <> code])
    :ok
  end

  @doc "What the builder of `code`, a substitute of `origin`, is told about where its tree starts."
  @spec note(String.t(), String.t(), result()) :: String.t()
  def note(origin, code, {:adopted, files}) do
    "## Where your tree starts\n" <>
      "#{code} replans #{origin}, which was cancelled. Your branch starts from the work #{origin} " <>
      "left on `task/#{origin}`, applied on top of the main as one commit `#{code}: ...`" <>
      files_line(files) <>
      ". Build on it: what the criteria take for granted from #{origin} is already here; do not redo it."
  end

  def note(origin, code, {:apart, files, conflicted}) do
    why =
      if conflicted == [],
        do: "your tree already holds work of #{code}, so it was not applied",
        else:
          "it conflicts with the main (in: #{Enum.join(conflicted, ", ")}), so it was not applied"

    "## Where your tree starts\n" <>
      "#{code} replans #{origin}, which was cancelled. #{origin}'s work is kept on the branch " <>
      "`task/#{origin}`" <>
      files_line(files) <>
      "; #{why}: your tree starts from the main without it. What the criteria take for granted " <>
      "from #{origin} is on that branch: read it there and bring what this task needs."
  end

  def note(origin, code, _nothing) do
    "## Where your tree starts\n" <>
      "#{code} replans #{origin}, which was cancelled and left no work that the main does not " <>
      "have: your tree starts from the main."
  end

  defp files_line([]), do: ""
  defp files_line(files), do: " (files: #{Enum.join(files, ", ")})"

  defp rev(root, ref) do
    case git(root, ["rev-parse", "--verify", "--quiet", ref]) do
      {:ok, hash} when hash != "" -> {:ok, hash}
      _ -> :none
    end
  end

  defp lines(output), do: String.split(output, ~r/\r?\n/, trim: true)

  defp git(dir, args) do
    case Command.run(dir, "git", args) do
      {:ok, %{code: 0, stdout: out}} -> {:ok, String.trim(out)}
      {:ok, result} -> {:error, {:git_failed, result}}
      {:error, _} = error -> error
    end
  end
end
