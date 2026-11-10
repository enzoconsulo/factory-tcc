defmodule Factory.Publishing.Worktree do
  @moduledoc """
  One `git worktree` per task: the task is built (and verified) in its own tree on the branch
  `task/<code>`, born from the HEAD of the main, and reaches the main only through
  `fast_forward/2`. Stateless: every function takes the repository root and derives the rest.

  Nothing here touches the main tree except `fast_forward/2` (no `checkout`; the only `stash`
  there is the one of by-products that blocks a fast-forward).
  Worktrees live OUTSIDE the project, under a short base path (`base/0`), so Windows paths stay
  under MAX_PATH and the project's `git status` is never dirtied. Git runs through
  `Factory.Tools.Command`, with `core.longpaths=true` on every call.

  Options shared by the functions that take `opts`: `:base` (overrides `base/0`).
  """

  require Logger

  alias Factory.Publishing.Git
  alias Factory.Tools.Command

  @type root :: Path.t()
  @type code :: String.t()
  @type entry :: %{path: Path.t(), branch: String.t() | nil, head: String.t()}

  # Safety bound on lockfile-only conflicts resolved in one rebase (one per replayed commit).
  @max_lockfile_rounds 100

  @doc "How agents share a project tree: `:shared` (default) or `:worktree`."
  @spec isolation() :: :shared | :worktree
  def isolation do
    case Application.get_env(:factory, :isolation, :shared) do
      :worktree -> :worktree
      _ -> :shared
    end
  end

  @doc "The directory that holds every worktree (short, outside the projects)."
  @spec base() :: Path.t()
  def base do
    case Application.get_env(:factory, :worktree_root) do
      nil -> default_base()
      configured -> configured
    end
  end

  defp default_base do
    case :os.type() do
      {:win32, _} -> "C:/wt"
      _ -> Path.join(System.tmp_dir!(), "factory-wt")
    end
  end

  @doc "Where the worktree of `code` lives: `<base>/<project_key>/<code>`."
  @spec path(term(), code(), keyword()) :: Path.t()
  def path(project_key, code, opts \\ []) do
    Path.join([Keyword.get(opts, :base) || base(), to_string(project_key), code])
  end

  @doc "The task branch: `task/<code>`."
  @spec branch(code()) :: String.t()
  def branch(code), do: "task/" <> code

  @doc "The branch checked out in the main tree at `root`."
  @spec main_branch(root()) :: {:ok, String.t()} | {:error, term()}
  def main_branch(root), do: git(root, ["symbolic-ref", "--short", "HEAD"])

  @doc """
  Makes sure the worktree of `code` exists and returns its path. Idempotent: an existing worktree
  of this repository is returned untouched.

  Otherwise checks the disk (`:free_mb` function and `:min_free_mb` in `opts`, defaulting to the
  real measure and `:worktree_min_free_mb`; an unknown measure does not block), creates
  `task/<code>` from the main's HEAD (reusing the branch if it already exists, which preserves
  earlier work) and adds the worktree.
  """
  @spec ensure(root(), term(), code(), keyword()) ::
          {:ok, Path.t()} | {:error, {:low_disk, non_neg_integer()}} | {:error, term()}
  def ensure(root, project_key, code, opts \\ []) do
    target = path(project_key, code, opts)

    with {:ok, entries} <- list(root) do
      if registered?(entries, target) and File.dir?(target) do
        {:ok, target}
      else
        create(root, target, code, opts)
      end
    end
  end

  defp create(root, target, code, opts) do
    with :ok <- check_disk(opts),
         {:ok, main} <- main_branch(root),
         {:ok, _} <- git(root, ["config", "core.longpaths", "true"]),
         :ok <- ensure_branch(root, branch(code), main),
         :ok <- prune(root),
         :ok <- File.mkdir_p(Path.dirname(target)),
         {:ok, _} <- git(root, ["worktree", "add", target, branch(code)]) do
      {:ok, target}
    end
  end

  defp check_disk(opts) do
    measure = Keyword.get(opts, :free_mb) || (&free_mb/1)

    minimum =
      Keyword.get(opts, :min_free_mb) ||
        Application.get_env(:factory, :worktree_min_free_mb, 1024)

    case measure.(Keyword.get(opts, :base) || base()) do
      {:ok, free} when free < minimum -> {:error, {:low_disk, free}}
      _ -> :ok
    end
  end

  defp ensure_branch(root, branch, main) do
    case git(root, ["rev-parse", "--verify", "--quiet", "refs/heads/" <> branch]) do
      {:ok, _} -> :ok
      {:error, {:git_failed, _}} -> with {:ok, _} <- git(root, ["branch", branch, main]), do: :ok
      error -> error
    end
  end

  @doc """
  Removes the worktree of `code` (and the directory if anything is left), then prunes.
  `delete_branch: true` also deletes `task/<code>`. Idempotent.
  """
  @spec remove(root(), term(), code(), keyword()) :: :ok | {:error, term()}
  def remove(root, project_key, code, opts \\ []) do
    target = path(project_key, code, opts)

    # The result is ignored on purpose: a worktree git does not know is removed by the directory.
    _ = git(root, ["worktree", "remove", "--force", target])
    _ = File.rm_rf(target)

    with :ok <- prune(root) do
      if Keyword.get(opts, :delete_branch, false),
        do: delete_branch(root, branch(code)),
        else: :ok
    end
  end

  defp delete_branch(root, branch) do
    case git(root, ["rev-parse", "--verify", "--quiet", "refs/heads/" <> branch]) do
      {:ok, _} -> with {:ok, _} <- git(root, ["branch", "-D", branch]), do: :ok
      {:error, {:git_failed, _}} -> :ok
      error -> error
    end
  end

  @doc """
  First half of a removal that does not hold the caller for long: the directory of the worktree
  is RENAMED to `<path>.removing-<n>` and git forgets it (`worktree prune`). Returns the renamed
  path, which `discard/1` deletes later (outside whatever lock the caller holds), or `nil` when
  nothing is left to delete. If the rename fails (a file open), it removes as `remove/4` does.
  """
  @spec detach(root(), term(), code(), keyword()) :: {:ok, Path.t() | nil} | {:error, term()}
  def detach(root, project_key, code, opts \\ []) do
    target = path(project_key, code, opts)
    aside = "#{target}.removing-#{System.unique_integer([:positive])}"

    pending =
      cond do
        not File.exists?(target) ->
          nil

        File.rename(target, aside) == :ok ->
          aside

        true ->
          _ = git(root, ["worktree", "remove", "--force", target])
          _ = File.rm_rf(target)
          nil
      end

    with :ok <- prune(root), do: {:ok, pending}
  end

  @doc "Second half of `detach/4`: deletes the renamed directory. `nil` is nothing to do."
  @spec discard(Path.t() | nil) :: :ok
  def discard(nil), do: :ok

  def discard(pending) do
    _ = File.rm_rf(pending)
    :ok
  end

  @doc "Deletes the leftovers `*.removing-<n>` of the project's worktrees directory."
  @spec discard_leftovers(term(), keyword()) :: :ok
  def discard_leftovers(project_key, opts \\ []) do
    dir = Path.dirname(path(project_key, "x", opts))

    case File.ls(dir) do
      {:ok, names} ->
        for name <- names, Regex.match?(~r/\.removing-\d+$/, name) do
          discard(Path.join(dir, name))
        end

        :ok

      {:error, _} ->
        :ok
    end
  end

  @doc """
  Deletes `task/<code>` only when it is an ancestor of the main branch (its work is integrated).
  Returns `:deleted` (also when there was no branch) or `:kept`: a branch with a commit the main
  does not have stays, so that nothing is lost.
  """
  @spec delete_branch_if_merged(root(), code()) :: :deleted | :kept
  def delete_branch_if_merged(root, code) do
    branch = branch(code)

    with {:ok, main} <- main_branch(root),
         {:ok, _} <- git(root, ["rev-parse", "--verify", "--quiet", "refs/heads/" <> branch]) do
      remove_if_ancestor(root, branch, main)
    else
      {:error, {:git_failed, _}} -> :deleted
      _error -> :kept
    end
  end

  defp remove_if_ancestor(root, branch, main) do
    with {:ok, _} <- git(root, ["merge-base", "--is-ancestor", branch, main]),
         :ok <- delete_branch(root, branch) do
      :deleted
    else
      _not_merged_or_failed -> :kept
    end
  end

  @doc "The worktrees of the repository (the main tree included), from `worktree list --porcelain`."
  @spec list(root()) :: {:ok, [entry()]} | {:error, term()}
  def list(root) do
    with {:ok, output} <- git(root, ["worktree", "list", "--porcelain"]) do
      entries =
        output
        |> String.split(~r/\r?\n\r?\n/, trim: true)
        |> Enum.map(&parse_entry/1)
        |> Enum.reject(&is_nil(&1.path))

      {:ok, entries}
    end
  end

  defp parse_entry(block) do
    block
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.reduce(%{path: nil, branch: nil, head: ""}, fn
      "worktree " <> path, acc -> %{acc | path: path}
      "HEAD " <> head, acc -> %{acc | head: head}
      "branch refs/heads/" <> name, acc -> %{acc | branch: name}
      _, acc -> acc
    end)
  end

  defp registered?(entries, target) do
    wanted = Path.expand(target)
    Enum.any?(entries, &(Path.expand(&1.path) == wanted))
  end

  @doc "Drops the records of worktrees whose directory is gone."
  @spec prune(root()) :: :ok | {:error, term()}
  def prune(root), do: with({:ok, _} <- git(root, ["worktree", "prune"]), do: :ok)

  @doc """
  Rebases `task/<code>` onto the main INSIDE its worktree.

  A conflict only in lockfiles is resolved by keeping the main's version; any other conflict
  aborts the rebase (the branch stays as it was) and returns the conflicting files.

  The state of the worktree does not matter when the main did not move (nothing to rebase). When
  it did, the by-products of a test run do not block: an untracked file never gets in the way,
  and a modified tracked file is stashed for the rebase and reapplied after it. If the
  reapplication conflicts, the tree goes back to the state it had (branch head restored, the
  modification reapplied, nothing lost) and the conflicting files are returned.
  """
  @spec rebase(root(), term(), code(), keyword()) ::
          {:ok, %{head: String.t(), moved?: boolean()}}
          | {:error, {:conflict, [Path.t()]}}
          | {:error, term()}
  def rebase(root, project_key, code, opts \\ []) do
    tree = path(project_key, code, opts)

    with {:ok, main} <- main_branch(root),
         {:ok, moved?} <- moved?(tree, main),
         :ok <- rebase_keeping_changes(tree, main, moved?),
         {:ok, head} <- git(tree, ["rev-parse", "HEAD"]) do
      {:ok, %{head: head, moved?: moved?}}
    end
  end

  defp rebase_keeping_changes(_tree, _main, false), do: :ok

  defp rebase_keeping_changes(tree, main, true) do
    with {:ok, before} <- git(tree, ["rev-parse", "HEAD"]),
         {:ok, stashed?} <- stash_tracked(tree) do
      case do_rebase(tree, main, true) do
        :ok -> reapply(tree, stashed?, before)
        error -> restore_after_failure(tree, stashed?, error)
      end
    end
  end

  # Only MODIFIED TRACKED files are stashed; untracked ones stay (they do not stop a rebase).
  defp stash_tracked(tree) do
    with {:ok, changes} <- git(tree, ["status", "--porcelain", "--untracked-files=no"]) do
      push_stash(tree, changes)
    end
  end

  defp push_stash(_tree, ""), do: {:ok, false}

  defp push_stash(tree, _changes) do
    with {:ok, _} <- git(tree, ["stash", "push", "-m", "factory: rebase by-products"]),
         do: {:ok, true}
  end

  defp reapply(_tree, false, _before), do: :ok

  defp reapply(tree, true, before) do
    case git(tree, ["stash", "pop"]) do
      {:ok, _} ->
        :ok

      {:error, {:git_failed, _}} ->
        files = unmerged(tree)
        # The stash is kept by git when its pop conflicts: go back to the old head and pop again.
        _ = git(tree, ["reset", "--hard", before])
        _ = git(tree, ["stash", "pop"])
        {:error, {:conflict, files}}

      error ->
        error
    end
  end

  defp unmerged(tree) do
    case conflicted(tree) do
      {:ok, files} -> files
      _ -> []
    end
  end

  defp restore_after_failure(_tree, false, error), do: error

  defp restore_after_failure(tree, true, error) do
    # The rebase ended (aborted or failed): put the modification back; the stash survives a failure.
    _ = git(tree, ["stash", "pop"])
    error
  end

  # The main has commits the task branch does not contain.
  defp moved?(tree, main) do
    case Command.run(tree, "git", ["merge-base", "--is-ancestor", main, "HEAD"]) do
      {:ok, %{code: 0}} -> {:ok, false}
      {:ok, %{code: 1}} -> {:ok, true}
      {:ok, result} -> {:error, {:git_failed, result}}
      error -> error
    end
  end

  defp do_rebase(tree, main, true) do
    case git(tree, ["rebase", main]) do
      {:ok, _} -> :ok
      {:error, {:git_failed, _}} -> settle_conflicts(tree, @max_lockfile_rounds)
      error -> error
    end
  end

  defp settle_conflicts(tree, 0), do: abort(tree, [])

  defp settle_conflicts(tree, rounds) do
    with {:ok, conflicted} <- conflicted(tree) do
      cond do
        conflicted == [] -> continue_or_skip(tree, rounds)
        Enum.all?(conflicted, &lockfile?/1) -> take_main_version(tree, conflicted, rounds)
        true -> abort(tree, conflicted)
      end
    end
  end

  defp conflicted(tree) do
    with {:ok, output} <- git(tree, ["diff", "--name-only", "--diff-filter=U"]) do
      {:ok, output |> String.split(~r/\r?\n/, trim: true) |> Enum.sort()}
    end
  end

  defp lockfile?(file) do
    file
    |> Path.basename()
    |> then(&(&1 in Enum.flat_map(Map.values(Git.lockfiles()), fn l -> l end)))
  end

  # During a rebase "ours" is the branch being rebased ONTO: the main.
  defp take_main_version(tree, files, rounds) do
    Enum.each(files, fn file ->
      with {:error, _} <- git(tree, ["checkout", "--ours", "--", file]) do
        _ = git(tree, ["rm", "-f", "--", file])
      end
    end)

    with {:ok, _} <- git(tree, ["add", "-A", "--"] ++ files) do
      continue_or_skip(tree, rounds)
    end
  end

  defp continue_or_skip(tree, rounds) do
    case git(tree, ["-c", "core.editor=true", "rebase", "--continue"]) do
      {:ok, _} -> :ok
      {:error, {:git_failed, _}} -> after_failed_continue(tree, rounds)
      error -> error
    end
  end

  defp after_failed_continue(tree, rounds) do
    with {:ok, conflicted} <- conflicted(tree) do
      if conflicted == [], do: skip_empty(tree, rounds), else: settle_conflicts(tree, rounds - 1)
    end
  end

  # The replayed commit became empty (it only touched lockfiles): drop it.
  defp skip_empty(tree, rounds) do
    case git(tree, ["rebase", "--skip"]) do
      {:ok, _} -> :ok
      {:error, {:git_failed, _}} -> settle_conflicts(tree, rounds - 1)
      error -> error
    end
  end

  defp abort(tree, conflicted) do
    # The abort result is ignored on purpose: the conflict list is the answer either way.
    _ = git(tree, ["rebase", "--abort"])
    {:error, {:conflict, conflicted}}
  end

  @doc """
  In the MAIN tree: `git merge --ff-only task/<code>`; returns the main's new hash.

  When the merge is refused by a local change in the main tree (a by-product of a command run
  there, e.g. a rewritten lockfile the task also changed), the tracked changes outside
  `_management/` are set aside with `git stash push -m "factory: main-tree by-products <date>"`
  (nothing is deleted: `git stash list` shows it) and the merge is tried once more.
  """
  @spec fast_forward(root(), code()) ::
          {:ok, String.t()} | {:error, :not_fast_forward} | {:error, term()}
  def fast_forward(root, code) do
    case git(root, ["merge", "--ff-only", branch(code)]) do
      {:ok, _} -> git(root, ["rev-parse", "HEAD"])
      {:error, {:git_failed, _} = failure} -> classify_merge_failure(root, code, failure)
      error -> error
    end
  end

  defp classify_merge_failure(root, code, failure) do
    case Command.run(root, "git", ["merge-base", "--is-ancestor", "HEAD", branch(code)]) do
      {:ok, %{code: 1}} -> {:error, :not_fast_forward}
      _ -> retry_after_stash(root, code, failure)
    end
  end

  defp retry_after_stash(root, code, failure) do
    name = "factory: main-tree by-products " <> Date.to_iso8601(Date.utc_today())

    with {:ok, changes} <- git(root, ["status", "--porcelain", "--untracked-files=no"]),
         true <- by_products?(changes),
         {:ok, _} <-
           git(root, ["stash", "push", "-m", name, "--", ".", ":(exclude)_management"]),
         {:ok, _} <- git(root, ["merge", "--ff-only", branch(code)]) do
      Logger.warning("worktree: main-tree by-products set aside in the stash \"#{name}\"")
      git(root, ["rev-parse", "HEAD"])
    else
      _ -> {:error, failure}
    end
  end

  # Some tracked change outside `_management/` (that one is committed by `sync_management/1`).
  defp by_products?(porcelain) do
    porcelain
    |> String.split(~r/\r?\n/, trim: true)
    |> Enum.any?(&(not String.contains?(&1, "_management/")))
  end

  @doc """
  The files the main changed since `task/<code>` left it (`merge-base..main`): tells whether the
  main moved only in `_management/**`.
  """
  @spec ahead_paths(root(), code()) :: {:ok, [Path.t()]} | {:error, term()}
  def ahead_paths(root, code) do
    with {:ok, main} <- main_branch(root),
         {:ok, fork} <- git(root, ["merge-base", main, branch(code)]),
         {:ok, output} <- git(root, ["diff", "--name-only", fork <> ".." <> main]) do
      {:ok, output |> String.split(~r/\r?\n/, trim: true) |> Enum.sort()}
    end
  end

  @doc """
  Free megabytes on the disk that holds `path`, or `:unknown` when it cannot be measured.
  """
  @spec free_mb(Path.t()) :: {:ok, non_neg_integer()} | :unknown
  def free_mb(path) do
    {:ok, _} = Application.ensure_all_started(:os_mon)

    case :disksup.get_disk_info(disk_id(path)) do
      [{_id, total, available, _capacity}] when total > 0 -> {:ok, div(available, 1024)}
      _ -> :unknown
    end
  catch
    _, _ -> :unknown
  end

  # Windows measures by drive; elsewhere by the nearest existing ancestor directory.
  defp disk_id(path) do
    expanded = Path.expand(path)

    case :os.type() do
      {:win32, _} -> expanded |> String.slice(0, 2) |> String.to_charlist()
      _ -> expanded |> existing_ancestor() |> String.to_charlist()
    end
  end

  defp existing_ancestor(path) do
    if File.exists?(path) or path == "/", do: path, else: existing_ancestor(Path.dirname(path))
  end

  defp git(dir, args) do
    case Command.run(dir, "git", ["-c", "core.longpaths=true" | args]) do
      {:ok, %{code: 0, stdout: output}} -> {:ok, String.trim(output)}
      {:ok, result} -> {:error, {:git_failed, result}}
      error -> error
    end
  end
end
