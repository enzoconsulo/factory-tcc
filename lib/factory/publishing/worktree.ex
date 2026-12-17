defmodule Factory.Publishing.Worktree do
  @moduledoc """
  One `git worktree` per task: the task is built (and verified) in its own tree on the branch
  `task/<code>`, born from the HEAD of the main, and reaches the main only through
  `fast_forward/2`. Stateless: every function takes the repository root and derives the rest.

  Nothing here touches the main tree except `fast_forward/2` (no `checkout`; the only `stash`es
  there are the ones of by-products and of untracked files that block a fast-forward).
  Worktrees live OUTSIDE the project, under a short base path (`base/0`), so Windows paths stay
  under MAX_PATH and the project's `git status` is never dirtied. Git runs through
  `Factory.Tools.Command`, with `core.longpaths=true` on every call. A transient lock
  (`index.lock`, `config.lock`, `packed-refs.lock`, "another git process") is retried 3 times
  (200, 400 and 800 ms) before it becomes an error; creating a worktree sets `gc.auto=0` on the
  repository, so an automatic gc never runs under a dispatch (FAB-503.5).

  Options shared by the functions that take `opts`: `:base` (overrides `base/0`).
  """

  require Logger

  alias Factory.Publishing.Git
  alias Factory.RawFile
  alias Factory.Tools.Command

  @type root :: Path.t()
  @type code :: String.t()
  @type entry :: %{path: Path.t(), branch: String.t() | nil, head: String.t()}

  # Safety bound on lockfile-only conflicts resolved in one rebase (one per replayed commit).
  @max_lockfile_rounds 100

  # The waits before each retry of a git command that met a transient lock
  # (`:worktree_lock_retries_ms` overrides them; the tests that plant a lock for good set `[]`).
  @lock_retries_ms [200, 400, 800]

  # The limit of the system's deletion of a set-aside directory (what is left goes by `File.rm_rf/1`).
  @discard_timeout 600_000
  @transient_lock ~r/index\.lock|config\.lock|packed-refs\.lock|could not lock config file|another git process/i

  @doc """
  How agents share a project tree (`config :factory, :isolation`): `:worktree`, a task in its own
  tree, is the default; `:shared`, the single tree, is the reserve, and only that exact value
  picks it. An absent key or any other value is `:worktree`.
  """
  @spec isolation() :: :shared | :worktree
  def isolation do
    case Application.get_env(:factory, :isolation) do
      :shared -> :shared
      _ -> :worktree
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
          {:ok, Path.t()}
          | {:ok, Path.t(), :created | :reused}
          | {:error, {:low_disk, non_neg_integer()}}
          | {:error, term()}
  def ensure(root, project_key, code, opts \\ []) do
    target = path(project_key, code, opts)

    with {:ok, entries} <- list(root),
         {:ok, outcome} <- reuse_or_create(root, entries, target, code, opts) do
      reply(target, outcome, opts)
    end
  end

  @doc """
  Makes sure a worktree with a DETACHED head exists at `path(project_key, name)`, creating it at
  `ref` when it is not there (same disk check as `ensure/4`). No branch is created or touched. An
  existing one is returned as it is. Returns `{:ok, path, :created | :reused}`.
  """
  @spec ensure_detached(root(), term(), String.t(), String.t(), keyword()) ::
          {:ok, Path.t(), :created | :reused} | {:error, term()}
  def ensure_detached(root, project_key, name, ref, opts \\ []) do
    target = path(project_key, name, opts)

    with {:ok, entries} <- list(root) do
      if registered?(entries, target) and File.dir?(target, [:raw]),
        do: {:ok, target, :reused},
        else: add_detached(root, target, ref, opts)
    end
  end

  defp add_detached(root, target, ref, opts) do
    with :ok <- check_disk(opts),
         :ok <- configure(root),
         :ok <- prune(root),
         :ok <- RawFile.mkdir_p(Path.dirname(target)),
         :ok <- clear_orphan(root, target),
         {:ok, _} <- git(root, ["worktree", "add", "--detach", target, ref]) do
      {:ok, target, :created}
    end
  end

  defp reuse_or_create(root, entries, target, code, opts) do
    if registered?(entries, target) and File.dir?(target, [:raw]) do
      {:ok, :reused}
    else
      with {:ok, _} <- create(root, target, code, opts), do: {:ok, :created}
    end
  end

  defp reply(target, outcome, opts) do
    if Keyword.get(opts, :report, false), do: {:ok, target, outcome}, else: {:ok, target}
  end

  defp create(root, target, code, opts) do
    with :ok <- check_disk(opts),
         {:ok, main} <- main_branch(root),
         :ok <- configure(root),
         :ok <- ensure_branch(root, branch(code), main),
         :ok <- prune(root),
         :ok <- RawFile.mkdir_p(Path.dirname(target)),
         :ok <- clear_orphan(root, target),
         {:ok, _} <- git(root, ["worktree", "add", target, branch(code)]) do
      {:ok, target}
    end
  end

  # Long paths on Windows, and no automatic gc under a dispatch (it would race the worktrees).
  defp configure(root) do
    with {:ok, _} <- git(root, ["config", "core.longpaths", "true"]),
         {:ok, _} <- git(root, ["config", "gc.auto", "0"]) do
      :ok
    end
  end

  # The path is free to `worktree add` only if nothing is there. A directory git does not know
  # (the registry was dropped while files stayed) is renamed out of the way, never deleted here.
  # A worktree of ANOTHER repository at the same path (another instance with the same base and
  # project id) is a wall: it is somebody's live tree.
  defp clear_orphan(root, target) do
    cond do
      not File.exists?(target, [:raw]) ->
        :ok

      owner(target, common_dir(root)) == :foreign ->
        Logger.warning(
          "worktree: #{target} belongs to another repository; it is left alone " <>
            "(configure :worktree_root per instance)"
        )

        {:error, {:path_busy, target}}

      true ->
        put_aside(target)
    end
  end

  defp put_aside(target) do
    case set_aside(target) do
      {:ok, aside} ->
        Logger.warning("worktree: unregistered leftover at #{target} set aside as #{aside}")
        :ok

      {:error, _} ->
        {:error, {:path_busy, target}}
    end
  end

  @doc """
  Renames `path` to `<path>.removing-<pid>-<n>` (what `discard_leftovers/2` deletes later; the OS
  pid keeps a new VM from reusing the name a stuck leftover of the previous one still holds).
  Returns the new path, or `{:error, reason}` when the rename is refused (a file open).
  """
  @spec set_aside(Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def set_aside(path) do
    aside = aside_name(path)

    case File.rename(path, aside) do
      :ok -> {:ok, aside}
      {:error, _} = error -> error
    end
  end

  defp aside_name(path),
    do: "#{path}.removing-#{System.pid()}-#{System.unique_integer([:positive])}"

  # A leftover being deleted: `.removing-<n>` (older) or `.removing-<pid>-<n>`.
  @removing ~r/\.removing-\d+(-\d+)?$/

  @doc """
  The directories of the project's worktrees directory that are no worktree of this repository
  (`entries` from `list/1`), are not a `*.removing-*` leftover and are not someone else's: a
  directory with no `.git` (what a removal left behind), or whose `.git` file points inside the
  git directory of `root`. A `.git` pointing at another repository (or a `.git` directory of its
  own) stays out, with one warning per call. Returns `[%{code:, tree:}]`.
  """
  @spec orphans(root(), term(), [entry()], keyword()) :: [%{code: code(), tree: Path.t()}]
  def orphans(root, project_key, entries, opts \\ []) do
    dir = Path.dirname(path(project_key, "x", opts))

    case File.ls(dir) do
      {:ok, names} ->
        common = common_dir(root)

        candidates =
          for name <- Enum.sort(names),
              not Regex.match?(@removing, name),
              tree = Path.join(dir, name),
              File.dir?(tree),
              not registered?(entries, tree) do
            {%{code: name, tree: tree}, owner(tree, common)}
          end

        warn_foreign(for {orphan, :foreign} <- candidates, do: orphan.tree)
        for {orphan, :ours} <- candidates, do: orphan

      {:error, _} ->
        []
    end
  end

  defp warn_foreign([]), do: :ok

  defp warn_foreign(trees) do
    Logger.warning(
      "worktree: #{Enum.join(trees, ", ")} belong to another repository; left alone " <>
        "(configure :worktree_root per instance)"
    )
  end

  # The git directory shared by every worktree of `root`, or `nil` when git cannot tell (then any
  # `.git` counts as someone else's: nothing is set aside on a guess).
  defp common_dir(root) do
    case git(root, ["rev-parse", "--git-common-dir"]) do
      {:ok, dir} -> dir |> Path.expand(root) |> comparable()
      _ -> nil
    end
  end

  # `:ours` for a directory with no `.git` or one whose `.git` file points inside `common`;
  # `:foreign` otherwise.
  defp owner(tree, common) do
    dot_git = Path.join(tree, ".git")

    cond do
      not File.exists?(dot_git) -> :ours
      File.dir?(dot_git) or common == nil -> :foreign
      inside?(gitdir(dot_git, tree), common) -> :ours
      true -> :foreign
    end
  end

  defp gitdir(dot_git, tree) do
    with {:ok, content} <- File.read(dot_git),
         [_, dir] <- Regex.run(~r/^gitdir:\s*(.+?)\s*$/m, content) do
      dir |> Path.expand(tree) |> comparable()
    else
      _ -> nil
    end
  end

  defp inside?(nil, _common), do: false
  defp inside?(dir, common), do: dir == common or String.starts_with?(dir, common <> "/")

  # Windows paths compare without case (the drive letter, above all).
  defp comparable(path) do
    case :os.type() do
      {:win32, _} -> path |> String.replace("\\", "/") |> String.downcase()
      _ -> path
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
  is RENAMED to `<path>.removing-<pid>-<n>` and git forgets it (`worktree prune`). Returns the renamed
  path, which `discard/1` deletes later (outside whatever lock the caller holds), or `nil` when
  nothing is left to delete. If the rename fails (a file open), it removes as `remove/4` does.
  """
  @spec detach(root(), term(), code(), keyword()) :: {:ok, Path.t() | nil} | {:error, term()}
  def detach(root, project_key, code, opts \\ []) do
    target = path(project_key, code, opts)
    aside = aside_name(target)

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

  # On Windows the system deletes it (`rd /s /q`: one process, outside the VM's file server; a
  # 29k-file `node_modules` in 23 s against 968 s by `File.rm_rf/1`, FAB-503.5), and a junction
  # inside goes without its target. What `rd` leaves (a file open, cut at its limit): `File.rm_rf/1`.
  def discard(pending) do
    _ =
      if match?({:win32, _}, :os.type()) do
        args = ["/c", "rd", "/s", "/q", String.replace(pending, "/", "\\")]
        Command.run(Path.dirname(pending), "cmd", args, timeout: @discard_timeout)
      end

    _ = if File.exists?(pending), do: File.rm_rf(pending)
    :ok
  end

  @doc """
  Deletes the leftovers `*.removing-*` of the project's worktrees directory. `opts[:discard_fun]`
  (default `discard/1`) does the deletion of each one: a seam for whoever runs this in the
  background and needs to observe or hold it.
  """
  @spec discard_leftovers(term(), keyword()) :: :ok
  def discard_leftovers(project_key, opts \\ []) do
    dir = Path.dirname(path(project_key, "x", opts))
    discard_fun = Keyword.get(opts, :discard_fun) || (&discard/1)

    case File.ls(dir) do
      {:ok, names} ->
        for name <- names, Regex.match?(@removing, name) do
          discard_fun.(Path.join(dir, name))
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
  aborts the rebase (the branch stays as it was) and returns the conflicting files. A git failure
  that is not a conflict is `{:error, {:git_failed, result}}` (never `{:conflict, []}`).

  The state of the worktree does not matter when the main did not move (nothing to rebase). When
  it did, the by-products of a test run do not block. A modified tracked file is kept for the
  rebase WITHOUT the stash stack (`refs/stash` is one per repository, shared by every worktree):
  `git stash create` gives a commit, `refs/factory/kept/<code>` points at it while the rebase
  runs, and `git stash apply <hash>` reapplies it afterwards. If a process dies in between, the
  next call applies what the ref points at (or, when it does not apply, renames it to
  `refs/factory/lost/<code>-<n>`: nothing is deleted). A conflict only in lockfiles at the
  reapplication keeps the rebased version; any other goes back to the state the tree had (branch
  head restored, the modification reapplied, nothing lost) and the files are returned.
  An UNTRACKED file that the main starts to track would stop the rebase: it is set aside with
  `git stash push --include-untracked -m "factory: <code> untracked replaced by the main"` (only
  pushed, never popped) and the main's version comes in.
  """
  @spec rebase(root(), term(), code(), keyword()) ::
          {:ok, %{head: String.t(), moved?: boolean()}}
          | {:error, {:conflict, [Path.t()]}}
          | {:error, term()}
  def rebase(root, project_key, code, opts \\ []) do
    tree = path(project_key, code, opts)
    clear_stale_lock(tree, opts)

    with {:ok, main} <- main_branch(root),
         :ok <- recover_kept(tree, code),
         {:ok, moved?} <- moved?(tree, main),
         :ok <- rebase_keeping_changes(tree, main, code, moved?),
         {:ok, head} <- git(tree, ["rev-parse", "HEAD"]) do
      {:ok, %{head: head, moved?: moved?}}
    end
  end

  @stale_lock_seconds 600

  @doc """
  Removes an `index.lock` that a killed git left in `dir`'s git directory (the main tree or a
  task's worktree: `git rev-parse --git-path` knows which). Only a lock older than
  `:stale_lock_seconds` (default 600, five times the command time limit: no git of the factory
  holds the index that long unless it was killed) is removed, with a warning that tells its age;
  a newer one may belong to a live git and is left alone. Never raises.
  """
  @spec clear_stale_lock(Path.t(), keyword()) :: :ok
  def clear_stale_lock(dir, opts \\ []) do
    limit = Keyword.get(opts, :stale_lock_seconds, @stale_lock_seconds)

    _ =
      with {:ok, lock} <- git(dir, ["rev-parse", "--git-path", "index.lock"]),
           lock = Path.expand(lock, dir),
           {:ok, %File.Stat{mtime: mtime}} <- File.stat(lock, time: :posix),
           age = System.os_time(:second) - mtime,
           true <- age > limit,
           :ok <- File.rm(lock) do
        Logger.warning("worktree: removed a stale index.lock in #{dir} (#{age}s old)")
      end

    :ok
  rescue
    _ -> :ok
  end

  defp kept_ref(code), do: "refs/factory/kept/" <> code

  # A change kept by a rebase that did not finish (the process died): put it back.
  defp recover_kept(tree, code) do
    case git(tree, ["rev-parse", "--verify", "--quiet", kept_ref(code)]) do
      {:ok, hash} ->
        _ = git(tree, ["rebase", "--abort"])
        apply_recovered(tree, code, hash)

      {:error, {:git_failed, _}} ->
        :ok

      error ->
        error
    end
  end

  defp apply_recovered(tree, code, hash) do
    case git(tree, ["stash", "apply", hash]) do
      {:ok, _} ->
        drop_kept(tree, code)

      {:error, {:git_failed, _}} ->
        _ = if unmerged(tree) != [], do: git(tree, ["reset", "--hard", "HEAD"])
        lose_kept(tree, code, hash)

      error ->
        error
    end
  end

  defp lose_kept(tree, code, hash) do
    lost = free_lost_ref(tree, code, 1)

    with {:ok, _} <- git(tree, ["update-ref", lost, hash]),
         :ok <- drop_kept(tree, code) do
      Logger.warning("worktree: the changes kept for #{code} did not apply; they are in #{lost}")
      :ok
    end
  end

  defp free_lost_ref(tree, code, n) do
    ref = "refs/factory/lost/#{code}-#{n}"

    case git(tree, ["rev-parse", "--verify", "--quiet", ref]) do
      {:ok, _} -> free_lost_ref(tree, code, n + 1)
      _ -> ref
    end
  end

  defp drop_kept(tree, code) do
    with {:ok, _} <- git(tree, ["update-ref", "-d", kept_ref(code)]), do: :ok
  end

  defp rebase_keeping_changes(_tree, _main, _code, false), do: :ok

  defp rebase_keeping_changes(tree, main, code, true) do
    with {:ok, before} <- git(tree, ["rev-parse", "HEAD"]),
         :ok <- set_aside_untracked(tree, code, main, "replaced by the main"),
         {:ok, kept} <- keep_tracked(tree, code) do
      case do_rebase(tree, main, true) do
        :ok -> reapply(tree, code, kept, before)
        error -> restore_after_failure(tree, code, kept, error)
      end
    end
  end

  # The untracked files of `tree` that `incoming` ADDS (since the common base) would be
  # overwritten: they go to the stash by name, which is only pushed to (never popped), so no
  # other process can be handed the wrong entry.
  defp set_aside_untracked(tree, code, incoming, why) do
    with {:ok, untracked} <- git(tree, ["ls-files", "--others", "--exclude-standard"]),
         true <- untracked != "",
         {:ok, added} <-
           git(tree, ["diff", "--name-only", "--diff-filter=A", "HEAD..." <> incoming]),
         [_ | _] = clash <- intersect(untracked, added),
         {:ok, _} <- stash_untracked(tree, code, why, clash) do
      Logger.warning("worktree: #{code}: untracked #{Enum.join(clash, ", ")} #{why}; stashed")
      :ok
    else
      false -> :ok
      [] -> :ok
      {:error, _} = error -> error
    end
  end

  defp stash_untracked(tree, code, why, files) do
    message = "factory: #{code} untracked #{why}"
    git(tree, ["stash", "push", "--include-untracked", "-m", message, "--"] ++ files)
  end

  defp intersect(untracked_output, added_output) do
    added = added_output |> lines() |> MapSet.new()
    untracked_output |> lines() |> Enum.filter(&MapSet.member?(added, &1))
  end

  defp lines(output), do: String.split(output, ~r/\r?\n/, trim: true)

  # Only MODIFIED TRACKED files are kept (untracked ones do not stop a rebase). Returns the hash
  # of the commit holding them, or `nil` when there is nothing to keep.
  defp keep_tracked(tree, code) do
    # `status` first: it refreshes the index, and `stash create` on a stale one sees no change.
    with {:ok, _} <- git(tree, ["status", "--porcelain", "--untracked-files=no"]),
         {:ok, output} <- git(tree, ["stash", "create", "factory: #{code} by-products"]) do
      case commit_hash(output) do
        nil -> {:ok, nil}
        hash -> pin_and_clean(tree, code, hash)
      end
    end
  end

  # The output may carry warnings of git (the streams are merged): the hash is the 40-hex word.
  defp commit_hash(output) do
    case Regex.run(~r/\b[0-9a-f]{40}\b/, output) do
      [hash] -> hash
      nil -> nil
    end
  end

  defp pin_and_clean(tree, code, hash) do
    with {:ok, _} <- git(tree, ["update-ref", kept_ref(code), hash]) do
      case git(tree, ["reset", "--hard"]) do
        {:ok, _} ->
          {:ok, hash}

        error ->
          _ = drop_kept(tree, code)
          error
      end
    end
  end

  defp reapply(_tree, _code, nil, _before), do: :ok

  defp reapply(tree, code, hash, before) do
    case git(tree, ["stash", "apply", hash]) do
      {:ok, _} -> drop_kept(tree, code)
      {:error, {:git_failed, _}} -> settle_reapply(tree, code, hash, before)
      error -> error
    end
  end

  defp settle_reapply(tree, code, hash, before) do
    files = unmerged(tree)

    if files != [] and Enum.all?(files, &lockfile?/1) do
      # A lockfile rewritten by a run, changed by the main as well: the rebased version stays.
      with {:ok, _} <- git(tree, ["checkout", "HEAD", "--"] ++ files), do: drop_kept(tree, code)
    else
      # Back to the old head, and the modification reapplied from the hash.
      _ = git(tree, ["reset", "--hard", before])
      _ = reapply_or_warn(tree, code, hash)
      {:error, {:conflict, files}}
    end
  end

  defp unmerged(tree) do
    case conflicted(tree) do
      {:ok, files} -> files
      _ -> []
    end
  end

  defp restore_after_failure(_tree, _code, nil, error), do: error

  defp restore_after_failure(tree, code, hash, error) do
    # The rebase ended (aborted or failed): put the modification back; the hash survives.
    _ = reapply_or_warn(tree, code, hash)
    error
  end

  # Puts the kept modification back; when that fails the hash is the only way to it, so say so.
  defp reapply_or_warn(tree, code, hash) do
    case git(tree, ["stash", "apply", hash]) do
      {:ok, _} ->
        drop_kept(tree, code)

      failure ->
        Logger.warning(
          "worktree: #{code}: the kept modification did not reapply; it survives as #{hash}: " <>
            inspect(failure)
        )

        failure
    end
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
      {:ok, _} ->
        :ok

      {:error, {:git_failed, _} = failure} ->
        settle_conflicts(tree, @max_lockfile_rounds, failure)

      error ->
        error
    end
  end

  @doc """
  Settles a rebase that stopped in `tree` after `failure` (the failed `git rebase`), with the rule
  of the plain rebase: a conflict only in lockfiles keeps the version underneath and goes on
  (a commit that became empty is dropped). Returns `:ok` when the rebase ended, `{:error,
  {:conflict, files}}` when a real conflict remains and `{:error, reason}` for any other failure;
  in both errors the rebase is aborted.
  """
  @spec settle_rebase(Path.t(), term()) :: :ok | {:error, term()}
  def settle_rebase(tree, failure), do: settle_conflicts(tree, @max_lockfile_rounds, failure)

  # `failure` is the last git failure: it is what is reported when there is no conflict to blame.
  defp settle_conflicts(tree, 0, failure), do: abort_failed(tree, failure)

  defp settle_conflicts(tree, rounds, failure) do
    case conflicted(tree) do
      {:ok, conflicted} -> settle(tree, conflicted, rounds, failure)
      error -> abort_with(tree, error)
    end
  end

  defp settle(tree, [], rounds, failure) do
    if rebase_in_progress?(tree),
      do: continue_or_skip(tree, rounds),
      else: abort_failed(tree, failure)
  end

  defp settle(tree, conflicted, rounds, _failure) do
    if Enum.all?(conflicted, &lockfile?/1),
      do: take_main_version(tree, conflicted, rounds),
      else: abort(tree, conflicted)
  end

  defp rebase_in_progress?(tree) do
    Enum.any?(["rebase-merge", "rebase-apply"], fn name ->
      case git(tree, ["rev-parse", "--git-path", name]) do
        {:ok, relative} -> tree |> Path.join(relative) |> Path.expand() |> File.dir?()
        _ -> false
      end
    end)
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
      {:error, {:git_failed, _} = failed} -> after_failed_continue(tree, rounds, failed)
      error -> error
    end
  end

  defp after_failed_continue(tree, rounds, failed) do
    with {:ok, conflicted} <- conflicted(tree) do
      if conflicted == [],
        do: skip_empty(tree, rounds),
        else: settle_conflicts(tree, rounds - 1, failed)
    end
  end

  # The replayed commit became empty (it only touched lockfiles): drop it.
  defp skip_empty(tree, rounds) do
    case git(tree, ["rebase", "--skip"]) do
      {:ok, _} -> :ok
      {:error, {:git_failed, _} = skipped} -> settle_conflicts(tree, rounds - 1, skipped)
      error -> error
    end
  end

  defp abort(tree, conflicted) when conflicted != [] do
    # The abort result is ignored on purpose: the conflict list is the answer either way.
    _ = git(tree, ["rebase", "--abort"])
    {:error, {:conflict, conflicted}}
  end

  # No file to blame: the rebase did not fail for a conflict.
  defp abort_failed(tree, failure) do
    _ = git(tree, ["rebase", "--abort"])
    {:error, failure}
  end

  defp abort_with(tree, error) do
    _ = git(tree, ["rebase", "--abort"])
    error
  end

  @doc """
  In the MAIN tree: `git merge --ff-only task/<code>`; returns the main's new hash.

  When the merge is refused by a local change in the main tree, it is set aside and the merge is
  tried once more: untracked files the branch adds go to `git stash push --include-untracked
  -m "factory: <code> untracked replaced by the task"`, and the tracked changes outside
  `_management/` (a by-product of a command run there, e.g. a rewritten lockfile the task also
  changed) to `git stash push -m "factory: main-tree by-products <date>"`. Nothing is deleted:
  `git stash list` shows it.

  `ref` fast-forwards to a commit instead of the branch (`code` then only names the stash): the
  integration bench's chain of a lot.
  """
  @spec fast_forward(root(), code(), String.t() | nil) ::
          {:ok, String.t()} | {:error, :not_fast_forward} | {:error, term()}
  def fast_forward(root, code, ref \\ nil) do
    ref = ref || branch(code)

    case git(root, ["merge", "--ff-only", ref]) do
      {:ok, _} -> git(root, ["rev-parse", "HEAD"])
      {:error, {:git_failed, _} = failure} -> classify_merge_failure(root, code, ref, failure)
      error -> error
    end
  end

  defp classify_merge_failure(root, code, ref, failure) do
    case Command.run(root, "git", ["merge-base", "--is-ancestor", "HEAD", ref]) do
      {:ok, %{code: 1}} -> {:error, :not_fast_forward}
      _ -> retry_after_stash(root, code, ref, failure)
    end
  end

  defp retry_after_stash(root, code, ref, failure) do
    with :ok <- set_aside_untracked(root, code, ref, "replaced by the task"),
         {:ok, _} <- git(root, ["merge", "--ff-only", ref]) do
      git(root, ["rev-parse", "HEAD"])
    else
      _ -> retry_after_tracked_stash(root, ref, failure)
    end
  end

  defp retry_after_tracked_stash(root, ref, failure) do
    name = "factory: main-tree by-products " <> Date.to_iso8601(Date.utc_today())

    with {:ok, changes} <- git(root, ["status", "--porcelain", "--untracked-files=no"]),
         true <- by_products?(changes),
         {:ok, _} <-
           git(root, ["stash", "push", "-m", name, "--", ".", ":(exclude)_management"]),
         {:ok, _} <- git(root, ["merge", "--ff-only", ref]) do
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
         {:ok, output} <-
           git(root, ["-c", "core.quotepath=off", "diff", "--name-only", fork <> ".." <> main]) do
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

  defp git(dir, args),
    do: git(dir, args, Application.get_env(:factory, :worktree_lock_retries_ms, @lock_retries_ms))

  defp git(dir, args, waits) do
    case Command.run(dir, "git", ["-c", "core.longpaths=true" | args]) do
      {:ok, %{code: 0, stdout: output}} ->
        {:ok, String.trim(output)}

      {:ok, result} ->
        case {waits, transient_lock?(result)} do
          {[wait | rest], true} ->
            Process.sleep(wait)
            git(dir, args, rest)

          _final ->
            {:error, {:git_failed, result}}
        end

      error ->
        error
    end
  end

  defp transient_lock?(%{stdout: output}), do: Regex.match?(@transient_lock, output)
end
