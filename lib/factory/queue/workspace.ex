defmodule Factory.Queue.Workspace do
  @moduledoc """
  Where a dispatch works.

    * `:shared` (the reserve, picked by `config :factory, :isolation`) — the project's own tree,
      as ever; no side effect.
    * `:worktree` (the default) — the task's own tree (`Factory.Publishing.Worktree`), on the
      branch `task/<code>`. The main tree keeps ONE writer, the system: nothing here lets an agent
      write to it.

  A worktree isolates FILES, not ports, local databases or caches: the battery of the verifier
  and a builder's rehearsal of it still share those, so they take turns
  (`Factory.Queue.Battery`).

  In `:worktree`, under the project gate in exclusive mode (released in an `after`):

    1. `sync_management/1` commits the management files left loose in the main tree, so the new
       worktree is born with the task's own markdown and the later fast-forward finds no loose
       file in the way;
    2. `Worktree.ensure/4` (idempotent: builder, verifier and reviewer all ask; the first creates);
    3. only for the builder, `Worktree.rebase/4`, so it starts on top of the current main. A
       conflict is rare by construction (disjoint areas) but must converge: `restart/4` renames
       the old branch to `task/<code>-conflict-<n>` (kept to be read) and starts again from the
       main.
    4. only for the builder of a replanned task (`replanned_from`), `Factory.Queue.Inheritance`:
       a tree with no work of its own yet takes the work the original left on `task/<origin>`,
       replayed onto the main, less the files the areas of its siblings (the other substitutes)
       claim and its own do not; the result carries `inheritance:`, the note for the builder's
       message saying where its tree starts (with the original's work, or from the main without
       it, and why).

  Options: `:isolation` (overrides the config), `:worktree_base`, `:free_mb`, `:min_free_mb`
  (forwarded to `Worktree`), `:gate_opts` (the `ProjectGate` options, e.g. `server:`),
  `:gate_wait_ms` (how long to wait in the gate's queue: 60 s by default; the older pair
  `:gate_attempts` and `:gate_sleep_ms` still works and means `(attempts - 1) * sleep`).

  The result is `{:wait, reason, seconds}` for what is not the work's fault (low disk, busy gate,
  git unavailable): the worker turns it into a wall, with no transition and no attempt.
  The dependencies (`Factory.Queue.Setup`, FAB-503.5): AFTER the gate is released, when the
  worktree is CREATED (the result carries `created?: true`) and before every builder and verifier
  dispatch, the tree's lockfiles are compared with the ones it was last set up for; a different
  fingerprint installs again (the `setup` stage of `_management/ci.json`, else the default of the
  ecosystem), or links the dependencies from the store of the tree's lockfiles (Node, installed
  once per lockfile beside the worktrees) or copies the main's (Elixir) when the task's areas touch
  no manifest.
  The reviewer only reads: it never installs on a reused tree. A failure only warns. The `setup`
  stage is not part of the verification battery. Options: `:setup_runner` (a double of the
  installer) and `:share_deps` (overrides `config :factory, :worktree_share_deps`).

  `refresh_main/2` gives the MAIN tree the same dependencies, for what runs a command there (the
  phase milestone): in `:worktree` nothing ever installs in it.

  `sweep/2` is the other end of the life of a worktree: it removes the ones whose task stopped.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Factory.Events
  alias Factory.Publishing.Git
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Inheritance
  alias Factory.Queue.Integration
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Setup
  alias Factory.Recovery
  alias Factory.Repo
  alias Factory.Tasks.Area
  alias Factory.Tasks.Task
  alias Factory.Tools.Command

  @type workspace :: %{
          required(:root) => Path.t(),
          required(:mode) => :shared | :worktree,
          optional(:created?) => boolean(),
          optional(:inheritance) => String.t()
        }

  @low_disk_wait_seconds 300
  @git_wait_seconds 30
  @default_gate_wait_ms 60_000
  @legacy_gate_attempts 20
  @legacy_gate_sleep_ms 500
  @stopped [:done, :cancelled, :blocked]

  @doc "The isolation mode of this dispatch: `opts[:isolation]`, else the config."
  @spec isolation(keyword()) :: :shared | :worktree
  def isolation(opts) do
    case Keyword.get(opts, :isolation) do
      mode when mode in [:shared, :worktree] -> mode
      _ -> Worktree.isolation()
    end
  end

  @doc "The options `Factory.Publishing.Worktree` understands, taken from the dispatch options."
  @spec worktree_opts(keyword()) :: keyword()
  def worktree_opts(opts) do
    [
      base: Keyword.get(opts, :worktree_base),
      free_mb: Keyword.get(opts, :free_mb),
      min_free_mb: Keyword.get(opts, :min_free_mb),
      discard: Keyword.get(opts, :discard),
      discard_fun: Keyword.get(opts, :discard_fun),
      setup_runner: Keyword.get(opts, :setup_runner),
      share_deps: Keyword.get(opts, :share_deps)
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  @doc "The workspace for `task` in `role` (see the moduledoc)."
  @spec for_task(map(), atom(), keyword()) ::
          {:ok, workspace()} | {:wait, atom(), pos_integer()}
  def for_task(task, role, opts \\ []) do
    case isolation(opts) do
      :shared -> {:ok, %{root: task.project.path, mode: :shared}}
      :worktree -> in_worktree(task, role, opts)
    end
  end

  # The gate is held for the git work only; the `setup` (minutes, in the worst case) runs after it
  # is released: on a created worktree, and before a builder (after its rebase) or a verifier.
  defp in_worktree(task, role, opts) do
    case exclusively(task.project.id, opts, fn -> prepare(task, role, opts) end) do
      {:ok, %{created?: created?, root: tree}} = ready ->
        _ =
          if created? or role in [:builder, :verifier],
            do: Setup.refresh(task.project.path, tree, task.code, setup_opts(opts, touched(task)))

        ready

      other ->
        other
    end
  end

  @doc """
  The `Factory.Queue.Setup.refresh/4` options for a dispatch with `opts` whose work touches
  `touched` (paths, or `:unknown`).
  """
  @spec setup_opts(keyword(), [Path.t()] | :unknown) :: keyword()
  def setup_opts(opts, touched) do
    [
      touched: touched,
      runner: Keyword.get(opts, :setup_runner),
      share: Keyword.get(opts, :share_deps)
    ]
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
  end

  @doc """
  The dependencies of the project's MAIN tree, for a command that runs there (the phase
  milestone, `Factory.Conception.Phases`): in `:worktree` nothing ever installs in it, so it is
  set up like a task's tree that touches no manifest (`Setup.refresh/4` with `touched: []`), from
  the store of its lockfiles among the project's worktrees (the store the sweep keeps). In
  `:shared` it is `:none` and nothing is touched. A failed install only warns; never raises.
  """
  @spec refresh_main(map(), keyword()) :: Setup.outcome()
  def refresh_main(project, opts \\ []) do
    case isolation(opts) do
      :shared ->
        :none

      :worktree ->
        stores = project.id |> trees_dir(worktree_opts(opts)) |> Setup.stores_dir()
        setup_opts = [stores: stores] ++ setup_opts(opts, [])
        Setup.refresh(project.path, project.path, "main", setup_opts)
    end
  end

  # The task's areas; not loaded counts as touching the manifest (installs, never shares).
  defp touched(%{areas: areas}) when is_list(areas), do: Enum.map(areas, & &1.path)
  defp touched(_task), do: :unknown

  defp prepare(task, role, opts) do
    root = task.project.path
    id = task.project.id
    wt_opts = worktree_opts(opts)

    Worktree.clear_stale_lock(root, wt_opts)

    with :ok <- sync_management(root),
         {:ok, tree, outcome} <-
           Worktree.ensure(root, id, task.code, Keyword.put(wt_opts, :report, true)),
         :ok <- start_on_main(role, root, id, task.code, wt_opts),
         {:ok, inherited} <- inherit(role, task, root, tree) do
      {:ok, Map.merge(%{root: tree, mode: :worktree, created?: outcome == :created}, inherited)}
    else
      {:error, reason} -> wait_for(reason, task)
    end
  end

  # The builder of a replanned task starts from the work its original left on `task/<origin>`
  # (`Factory.Queue.Inheritance`, R-W3); the note says where the tree starts, adopted or not.
  defp inherit(:builder, task, root, tree) do
    case origin(task) do
      nil ->
        {:ok, %{}}

      %{code: code} = origin ->
        case Inheritance.adopt(root, tree, task.code, Map.merge(origin, claims(task))) do
          {:error, _} = error -> error
          result -> {:ok, %{inheritance: Inheritance.note(code, task.code, result)}}
        end
    end
  end

  defp inherit(_role, _task, _root, _tree), do: {:ok, %{}}

  # The original, code and area paths (its areas say which `_management/` files are its work,
  # FAB-407.17): preloaded (`replanned_from`, `replanned_from: :areas`), else read by
  # `replanned_from_id`.
  defp origin(%{replanned_from: %Task{} = original}),
    do: original |> Repo.preload(:areas) |> origin_of()

  defp origin(%{replanned_from: %{code: code} = original}) when is_binary(code),
    do: origin_of(original)

  defp origin(%{replanned_from_id: id}) when is_integer(id) do
    case Repo.one(from(t in Task, where: t.id == ^id, preload: :areas)) do
      nil -> nil
      original -> origin_of(original)
    end
  end

  defp origin(_task), do: nil

  defp origin_of(%{code: code} = original), do: %{code: code, areas: area_paths(original)}

  defp area_paths(record) do
    case Map.get(record, :areas) do
      areas when is_list(areas) -> Enum.map(areas, & &1.path)
      _none -> []
    end
  end

  # The areas of the task that inherits (`own`) and of the other substitutes of its original, in
  # any state (`siblings`): a file of the original that only a sibling claims stays for it (R-Z29).
  defp claims(task), do: %{own: own_areas(task), siblings: sibling_areas(task)}

  defp own_areas(%Task{} = task), do: task |> Repo.preload(:areas) |> area_paths()
  defp own_areas(task), do: area_paths(task)

  defp sibling_areas(task) do
    case original_id(task) do
      nil ->
        []

      id ->
        Repo.all(
          from(a in Area,
            join: t in Task,
            on: a.task_id == t.id,
            where: t.replanned_from_id == ^id and t.code != ^task.code,
            select: a.path
          )
        )
    end
  end

  defp original_id(%{replanned_from_id: id}) when is_integer(id), do: id
  defp original_id(%{replanned_from: %{id: id}}) when is_integer(id), do: id
  defp original_id(_task), do: nil

  defp wait_for({:low_disk, free}, task) do
    Logger.warning("workspace: task #{task.code} waits, #{free} MB free on the worktrees disk")
    {:wait, :low_disk, @low_disk_wait_seconds}
  end

  defp wait_for(reason, task) do
    Logger.warning("workspace: task #{task.code} waits, git failed: #{inspect(reason)}")
    {:wait, :git_failed, @git_wait_seconds}
  end

  # Only the builder moves its branch; the others take the tree as it is.
  defp start_on_main(:builder, root, id, code, wt_opts) do
    case Worktree.rebase(root, id, code, wt_opts) do
      {:ok, _} -> :ok
      {:error, {:conflict, _files}} -> restart(root, id, code, wt_opts)
      {:error, _} = error -> error
    end
  end

  defp start_on_main(_role, _root, _id, _code, _wt_opts), do: :ok

  @doc """
  Starts the task over from the main: the worktree is removed, the old branch is kept as
  `task/<code>-conflict-<n>` and the worktree is created again. Returns `:ok` or `{:error, reason}`.
  """
  @spec restart(Path.t(), term(), String.t(), keyword()) :: :ok | {:error, term()}
  def restart(root, project_id, code, wt_opts) do
    branch = Worktree.branch(code)

    # What was not committed is kept on the branch that is about to be put aside.
    keep_loose(
      Worktree.path(project_id, code, wt_opts),
      "#{code}: work kept before restarting from the main"
    )

    # Under the gate the directory is only renamed; deleting it (slow) happens outside.
    with {:ok, _aside} <- Worktree.detach(root, project_id, code, wt_opts),
         {:ok, kept} <- free_branch_name(root, branch, 1),
         {:ok, _} <- git(root, ["branch", "-m", branch, kept]),
         :ok <- Inheritance.forget(root, code),
         {:ok, _tree} <- Worktree.ensure(root, project_id, code, wt_opts) do
      Logger.warning("workspace: #{code} conflicted with the main; old work kept in #{kept}")
      discard_leftovers(project_id, wt_opts)
      :ok
    end
  end

  # Deletes the `*.removing-*` directories of the project (the swept worktrees, the set-aside
  # orphans, a restarted tree) in `Factory.TaskSupervisor`, so neither the caller (the autopilot,
  # the job that finished the task) nor the gate waits for the slow `rm_rf`. If the background task
  # dies, the next sweep deletes what is left. `discard: :sync` waits for it.
  #
  # ONE discard per project at a time (`alone/2`, under `discard_name/2`).
  defp discard_leftovers(project_id, wt_opts) do
    run = fn -> Worktree.discard_leftovers(project_id, wt_opts) end

    case Keyword.get(wt_opts, :discard, :async) do
      :sync ->
        run.()

      _async ->
        start = fn -> alone(discard_name(project_id, wt_opts), run) end

        case Elixir.Task.Supervisor.start_child(Factory.TaskSupervisor, start) do
          {:ok, _pid} -> :ok
          _not_started -> :ok
        end
    end
  end

  @doc """
  The `:global` name the running background discard of the project's worktrees directory holds
  (one per directory; `wt_opts` as `worktree_opts/1` gives).
  """
  @spec discard_name(term(), keyword()) :: {:factory_discard, Path.t()}
  def discard_name(project_id, wt_opts), do: {:factory_discard, trees_dir(project_id, wt_opts)}

  @doc "The `:global` name the running deferred sweep (`busy: :defer`) of the project holds."
  @spec sweep_name(term(), keyword()) :: {:factory_sweep, Path.t()}
  def sweep_name(project_id, wt_opts), do: {:factory_sweep, trees_dir(project_id, wt_opts)}

  defp trees_dir(project_id, wt_opts),
    do: project_id |> Worktree.path("x", wt_opts) |> Path.dirname() |> Path.expand()

  # Runs `run` in the calling process unless another process runs it for the same `key`: the one
  # running holds the `:global` name `key` (freed when it dies), and a request that finds it asks
  # for "again"; the running one does ONE more round at the end, however many requests came
  # meanwhile.
  #
  # A request counts only once the holder TOOK it (`{:alone_taken, ref}`): the holder answers
  # every request it reads between rounds, before the round that covers it; one that lands after
  # its last read is never answered, and the requester, seeing the holder end (`:DOWN`), tries to
  # become the holder itself. Nothing in between is lost: a request is either taken by a round
  # still to come or redone by its own requester.
  defp alone(key, run) do
    case :global.register_name(key, self()) do
      :yes -> rounds(key, run)
      :no -> ask_again(key, run)
    end
  end

  # The holder may end between the lookup and the message, or after its last read of the mailbox:
  # either way the request is not taken and the `:DOWN` sends the requester back to the start.
  defp ask_again(key, run) do
    case :global.whereis_name(key) do
      :undefined ->
        alone(key, run)

      holder ->
        ref = Process.monitor(holder)
        send(holder, {:alone_again, key, self(), ref})

        receive do
          {:alone_taken, ^ref} ->
            Process.demonitor(ref, [:flush])
            :ok

          {:DOWN, ^ref, :process, _pid, _reason} ->
            alone(key, run)
        end
    end
  end

  # After the release nothing is read: a request that arrives then is answered by the `:DOWN`.
  defp rounds(key, run) do
    run.()

    if take_requests(key, false) do
      rounds(key, run)
    else
      :global.unregister_name(key)
      :ok
    end
  end

  # Takes every request waiting in the mailbox (they all ask for the same single round) and
  # answers each one; true when there was any.
  defp take_requests(key, taken?) do
    receive do
      {:alone_again, ^key, from, ref} ->
        send(from, {:alone_taken, ref})
        take_requests(key, true)
    after
      0 -> taken?
    end
  end

  # Commits whatever is loose in `tree` (the tree's own .gitignore applies). Best effort.
  defp keep_loose(tree, message) do
    with true <- File.dir?(tree),
         {:ok, status} when status != "" <- git(tree, ["status", "--porcelain"]),
         {:ok, _} <- git(tree, ["add", "-A"]),
         {:ok, _} <- git(tree, ["commit", "-m", message]) do
      :ok
    else
      _nothing_or_failed -> :ok
    end
  end

  defp free_branch_name(root, branch, n) do
    candidate = "#{branch}-conflict-#{n}"

    case git(root, ["rev-parse", "--verify", "--quiet", "refs/heads/" <> candidate]) do
      {:ok, _} -> free_branch_name(root, branch, n + 1)
      {:error, {:git_failed, _}} -> {:ok, candidate}
      error -> error
    end
  end

  @doc """
  Removes the worktrees whose task stopped (`done`, `cancelled`, `blocked`, or no longer exists).
  Idempotent; never raises (a git error becomes a warning); in `:shared` it is a no-op.

  For each one: loose work in the task's areas is committed on ITS OWN branch (nothing is ever
  lost: if that commit is refused the worktree stays); the directory is removed; the branch is
  deleted only when the task is `done` (already on the main). `cancelled`, `blocked` and unknown
  tasks keep it, readable, and `Worktree.ensure/4` reuses it if the task comes back. Ends with
  `Worktree.prune/1`. Takes the project gate (a busy gate skips the sweep). A worktree of a live
  task is untouched. `opts` are those of `for_task/3`.

  The dependency stores (`Factory.Queue.Setup`, `_deps/<lock_digest>`) that no live worktree uses
  go the same way (renamed under the gate, deleted after it is released), except the one of the
  main's lockfiles: the next dispatch will want it.

  Each sweep reports what it cost under the gate: the event `[:factory, :worktree, :sweep]`
  (`%{duration_ms:, trees:, removed:}`, `%{project_id:}`; `trees` counts the task worktrees it
  visited) and one `info` line.

  `busy: :defer` (the sweep after a task stops) does not skip a busy gate: the sweep is redone in
  the background, waiting its turn at the gate, one per project at a time (the gate may be held by
  a sweep that read the task before it stopped; skipping would leave its worktree for good when no
  round comes after). The caller still never waits.

  Returns what it did, one `%{code:, status:, preserved:, branch:}` per removed worktree.
  """
  @spec sweep(map(), keyword()) :: [map()]
  def sweep(project, opts \\ []) do
    case isolation(opts) do
      :worktree -> sweep_exclusively(project, opts)
      :shared -> []
    end
  rescue
    exception ->
      Logger.warning("workspace: sweep failed: #{Exception.message(exception)}")
      []
  end

  # One attempt at the gate: sweeping is opportunistic, a busy gate means "next time". The removal
  # of the directories (slow) happens after the gate is released.
  defp sweep_exclusively(project, opts) do
    opts = Keyword.put_new(opts, :gate_attempts, 1)

    case exclusively(project.id, opts, fn -> sweep_all(project, opts) end) do
      {:wait, :gate_busy, _seconds} ->
        if Keyword.get(opts, :busy) == :defer, do: defer_sweep(project, opts)
        []

      done ->
        discard_leftovers(project.id, worktree_opts(opts))
        Enum.map(done, &Map.delete(&1, :pending))
    end
  end

  # The sweep that found the gate busy, in `Factory.TaskSupervisor`, waiting in the gate's queue
  # (`:gate_wait_ms`, 60 s by default); still busy after that, it gives up with a warning.
  defp defer_sweep(project, opts) do
    waiting = Keyword.drop(opts, [:busy, :gate_attempts, :gate_sleep_ms])
    run = fn -> deferred_round(project, waiting) end
    start = fn -> alone(sweep_name(project.id, worktree_opts(opts)), run) end
    _ = Elixir.Task.Supervisor.start_child(Factory.TaskSupervisor, start)
    :ok
  end

  defp deferred_round(project, opts) do
    case exclusively(project.id, opts, fn -> sweep_all(project, opts) end) do
      {:wait, :gate_busy, _seconds} ->
        Logger.warning("workspace: deferred sweep of project #{project.id}: the gate stayed busy")

      _done ->
        discard_leftovers(project.id, worktree_opts(opts))
    end
  rescue
    exception ->
      Logger.warning("workspace: deferred sweep failed: #{Exception.message(exception)}")
  end

  defp sweep_all(project, opts) do
    started = System.monotonic_time(:millisecond)
    wt_opts = worktree_opts(opts)

    {done, entries, visited} =
      case Worktree.list(project.path) do
        {:ok, entries} ->
          trees = Enum.flat_map(entries, &task_entry(&1, project, wt_opts))
          removed = Enum.flat_map(trees, &sweep_entry(&1, project, wt_opts))
          set_aside_orphans(entries, project, wt_opts)
          {removed, entries, length(trees)}

        {:error, reason} ->
          Logger.warning("workspace: sweep could not list the worktrees: #{inspect(reason)}")
          {[], nil, 0}
      end

    drop_bench(project, wt_opts)
    if entries, do: set_aside_stores(project, entries, wt_opts)
    _ = Worktree.prune(project.path)
    report_sweep(project, visited, length(done), System.monotonic_time(:millisecond) - started)
    done
  end

  defp report_sweep(project, trees, removed, ms) do
    Events.emit(
      [:factory, :worktree, :sweep],
      %{duration_ms: ms, trees: trees, removed: removed},
      %{project_id: project.id}
    )

    Logger.info(
      "workspace: sweep of project #{project.id}: #{trees} trees, #{removed} removed, " <>
        "#{ms} ms under the gate"
    )
  end

  # The stores of the lockfiles no worktree still on disk has (a removed one was renamed away),
  # except the main's: renamed to `_deps-<name>.removing-*` among the worktrees, which the discard
  # deletes once the gate is released. A store being installed has a live worktree: it stays.
  defp set_aside_stores(project, entries, wt_opts) do
    dir = trees_dir(project.id, wt_opts)
    stores = Setup.stores_dir(dir)

    # git lists the main tree first (its path may be spelt otherwise than `project.path`).
    live =
      for %{path: path} <- Enum.drop(entries, 1), File.dir?(path), do: Setup.lock_digest(path)

    keep = [Setup.lock_digest(project.path) | live]

    _ =
      with {:ok, names} <- File.ls(stores) do
        for name <- names, name not in keep, do: set_aside_store(dir, stores, name)
      end

    :ok
  end

  defp set_aside_store(dir, stores, name) do
    aside =
      Path.join(
        dir,
        "#{Setup.stores_name()}-#{name}.removing-#{System.pid()}-" <>
          "#{System.unique_integer([:positive])}"
      )

    with {:error, reason} <- File.rename(Path.join(stores, name), aside),
         do: Logger.warning("workspace: store #{name} stays: #{inspect(reason)}")
  end

  # The integration bench (`Factory.Queue.Integration`) is kept while the project has a task that
  # is not terminal; after that it is renamed away like any swept worktree (the slow deletion
  # happens after the gate is released).
  defp drop_bench(project, wt_opts) do
    open? =
      Repo.exists?(
        from(t in Task, where: t.project_id == ^project.id and t.status not in ^@stopped)
      )

    _ =
      if not open?,
        do: Worktree.detach(project.path, project.id, Integration.bench_code(), wt_opts)

    :ok
  end

  # Directories git has no record of (a removal that left files behind) whose task stopped or does
  # not exist: renamed to `*.removing-*`, which the sweep deletes once the gate is released. A
  # live task's directory is not touched, nor is one that cannot be renamed (it is retried), nor a
  # worktree of another repository at the same path (`Worktree.orphans/4` leaves it out).
  defp set_aside_orphans(entries, project, wt_opts) do
    for %{code: code, tree: tree} <- Worktree.orphans(project.path, project.id, entries, wt_opts),
        code != Setup.stores_name(),
        stopped_task?(project, code) do
      case Worktree.set_aside(tree) do
        {:ok, _aside} -> :ok
        {:error, reason} -> Logger.warning("workspace: orphan #{tree} stays: #{inspect(reason)}")
      end
    end

    :ok
  end

  defp stopped_task?(project, code) do
    case Repo.get_by(Task, project_id: project.id, code: code) do
      nil -> true
      task -> task.status in @stopped
    end
  end

  # Only the worktrees this system made: `task/<code>` at the path `Worktree.path/3` gives.
  defp task_entry(%{branch: "task/" <> code, path: path}, project, wt_opts) do
    expected = Worktree.path(project.id, code, wt_opts)

    if Path.expand(path) == Path.expand(expected),
      do: [%{code: code, tree: path}],
      else: []
  end

  defp task_entry(_entry, _project, _wt_opts), do: []

  defp sweep_entry(%{code: code, tree: tree}, project, wt_opts) do
    task = Task |> Repo.get_by(project_id: project.id, code: code) |> Repo.preload(:areas)
    status = if task, do: task.status, else: :gone

    if status in [:gone | @stopped],
      do: remove_stopped(task, status, code, tree, project, wt_opts),
      else: []
  end

  defp remove_stopped(task, status, code, tree, project, wt_opts) do
    message = "#{code}: work kept before the worktree was removed"

    # With no task there are no areas to name: everything loose goes to the branch.
    preserved =
      if task do
        if File.dir?(tree), do: Recovery.preserve_work(task, tree, message)
      else
        keep_loose(tree, message)
        nil
      end

    if unsaved?(task, tree) do
      Logger.warning("workspace: #{code} keeps its worktree: loose work could not be committed")
      []
    else
      pending =
        case Worktree.detach(project.path, project.id, code, wt_opts) do
          {:ok, aside} -> aside
          _failed -> nil
        end

      branch = if status == :done, do: delete_if_merged(project, code), else: :kept
      [%{code: code, status: status, preserved: preserved, branch: branch, pending: pending}]
    end
  end

  defp delete_if_merged(project, code) do
    case Worktree.delete_branch_if_merged(project.path, code) do
      :kept ->
        Logger.warning("workspace: #{code} is done but its branch has work the main lacks: kept")
        :kept

      :deleted ->
        :deleted
    end
  end

  # With no task to name the areas (gone), anything loose counts: the directory is not thrown away.
  defp unsaved?(task, tree) do
    cond do
      not File.dir?(tree) -> false
      task == nil -> match?({:ok, status} when status != "", git(tree, ["status", "--porcelain"]))
      true -> match?({:ok, [_ | _]}, Git.uncommitted(tree, Enum.map(task.areas, & &1.path)))
    end
  end

  @doc """
  The tasks of `project` with a live worktree: `%{code:, branch:, role:}`, where `role` is the
  agent in flight on it (from `in_flight`, the entries of `Factory.Agents.Supervisor.list/0` with
  their `:task` loaded) or `nil`. Read-only; a git failure is an empty list.
  """
  @spec live(map(), [map()]) :: [%{code: String.t(), branch: String.t(), role: atom() | nil}]
  def live(project, in_flight \\ []) do
    case Worktree.list(project.path) do
      {:ok, entries} ->
        for %{branch: "task/" <> code = branch, path: path} <- entries,
            Path.expand(path) != Path.expand(project.path) do
          %{code: code, branch: branch, role: role_in_flight(in_flight, project, code)}
        end

      {:error, _reason} ->
        []
    end
  end

  defp role_in_flight(in_flight, project, code) do
    Enum.find_value(in_flight, fn
      %{role: role, task: %{code: ^code, project_id: id}} when id == project.id -> role
      _other -> nil
    end)
  end

  @doc """
  Commits ONLY `_management/` in the main tree when something there is loose (phase plan,
  security report, roadmap state, task markdown), tolerating everything else — the same pattern
  as the conception commit. Nothing to commit is `:ok`.
  """
  @spec sync_management(Path.t()) :: :ok | {:error, term()}
  def sync_management(root) do
    with {:ok, [_ | _]} <- Git.uncommitted(root, ["_management"]),
         {:ok, outside} <- Git.changes_outside(root, ["_management"]),
         {:ok, _} <-
           Git.commit(root, ["_management"], "chore(management): sync", tolerate: outside) do
      :ok
    else
      {:ok, []} -> :ok
      {:error, {:git_failed, %{stdout: out}}} = error -> nothing_to_commit?(out, error)
      other -> other
    end
  end

  defp nothing_to_commit?(output, error) do
    if String.contains?(output, "nothing to commit"), do: :ok, else: error
  end

  @doc """
  Runs `fun` holding the project gate in exclusive mode, waiting its turn in the gate's queue
  (`:gate_wait_ms`, 60 s by default; no polling); a gate still busy after that is
  `{:wait, :gate_busy, seconds}`. Released in an `after`.
  """
  @spec exclusively(term(), keyword(), (-> result)) ::
          result | {:wait, :gate_busy, pos_integer()}
        when result: term()
  def exclusively(project_id, opts, fun) do
    gate_opts = Keyword.get(opts, :gate_opts, []) ++ [wait_ms: gate_wait_ms(opts)]

    case ProjectGate.enter(project_id, :exclusive, gate_opts) do
      :ok ->
        try do
          fun.()
        after
          ProjectGate.leave(project_id, gate_opts)
        end

      {:busy, _reason} ->
        {:wait, :gate_busy, ProjectGate.retry_seconds()}
    end
  end

  # `0` means a single try, which is what `gate_attempts: 1` always meant.
  defp gate_wait_ms(opts) do
    cond do
      Keyword.has_key?(opts, :gate_wait_ms) ->
        Keyword.fetch!(opts, :gate_wait_ms)

      Keyword.has_key?(opts, :gate_attempts) or Keyword.has_key?(opts, :gate_sleep_ms) ->
        attempts = Keyword.get(opts, :gate_attempts, @legacy_gate_attempts)
        sleep = Keyword.get(opts, :gate_sleep_ms, @legacy_gate_sleep_ms)
        max(attempts - 1, 0) * sleep

      true ->
        @default_gate_wait_ms
    end
  end

  defp git(dir, args) do
    case Command.run(dir, "git", ["-c", "core.longpaths=true" | args]) do
      {:ok, %{code: 0, stdout: output}} -> {:ok, String.trim(output)}
      {:ok, result} -> {:error, {:git_failed, result}}
      error -> error
    end
  end
end
