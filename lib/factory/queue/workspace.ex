defmodule Factory.Queue.Workspace do
  @moduledoc """
  Where a dispatch works.

    * `:shared` (the default, `config :factory, :isolation`) — the project's own tree, as ever;
      no side effect.
    * `:worktree` — the task's own tree (`Factory.Publishing.Worktree`), on the branch
      `task/<code>`. The main tree keeps ONE writer, the system: nothing here lets an agent write
      to it.

  In `:worktree`, under the project gate in exclusive mode (released in an `after`):

    1. `sync_management/1` commits the management files left loose in the main tree, so the new
       worktree is born with the task's own markdown and the later fast-forward finds no loose
       file in the way;
    2. `Worktree.ensure/4` (idempotent: builder, verifier and reviewer all ask; the first creates);
    3. only for the builder, `Worktree.rebase/4`, so it starts on top of the current main. A
       conflict is rare by construction (disjoint areas) but must converge: `restart/4` renames
       the old branch to `task/<code>-conflict-<n>` (kept to be read) and starts again from the
       main.

  Options: `:isolation` (overrides the config), `:worktree_base`, `:free_mb`, `:min_free_mb`
  (forwarded to `Worktree`), `:gate_opts` (the `ProjectGate` options, e.g. `server:`),
  `:gate_attempts` and `:gate_sleep_ms` (how long to insist on the gate: 20 x 500ms by default).

  The result is `{:wait, reason, seconds}` for what is not the work's fault (low disk, busy gate,
  git unavailable): the worker turns it into a wall, with no transition and no attempt.
  `release/1` and the cleanup of finished tasks belong to a later step.
  """

  require Logger

  alias Factory.Publishing.Git
  alias Factory.Publishing.Worktree
  alias Factory.Queue.ProjectGate
  alias Factory.Tools.Command

  @type workspace :: %{root: Path.t(), mode: :shared | :worktree}

  @low_disk_wait_seconds 300
  @git_wait_seconds 30
  @default_gate_attempts 20
  @default_gate_sleep_ms 500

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
      min_free_mb: Keyword.get(opts, :min_free_mb)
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

  defp in_worktree(task, role, opts) do
    exclusively(task.project.id, opts, fn -> prepare(task, role, opts) end)
  end

  defp prepare(task, role, opts) do
    root = task.project.path
    id = task.project.id
    wt_opts = worktree_opts(opts)

    with :ok <- sync_management(root),
         {:ok, tree} <- Worktree.ensure(root, id, task.code, wt_opts),
         :ok <- start_on_main(role, root, id, task.code, wt_opts) do
      {:ok, %{root: tree, mode: :worktree}}
    else
      {:error, reason} -> wait_for(reason, task)
    end
  end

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
      # Loose work of an interrupted turn: it is not thrown away, and not rebased under it.
      {:error, :dirty} -> :ok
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

    with :ok <- Worktree.remove(root, project_id, code, wt_opts),
         {:ok, kept} <- free_branch_name(root, branch, 1),
         {:ok, _} <- git(root, ["branch", "-m", branch, kept]),
         {:ok, _tree} <- Worktree.ensure(root, project_id, code, wt_opts) do
      Logger.warning("workspace: #{code} conflicted with the main; old work kept in #{kept}")
      :ok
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
  Runs `fun` holding the project gate in exclusive mode, insisting a few seconds; a busy gate
  after that is `{:wait, :gate_busy, seconds}`. Released in an `after`.
  """
  @spec exclusively(term(), keyword(), (-> result)) ::
          result | {:wait, :gate_busy, pos_integer()}
        when result: term()
  def exclusively(project_id, opts, fun) do
    gate_opts = Keyword.get(opts, :gate_opts, [])
    attempts = Keyword.get(opts, :gate_attempts, @default_gate_attempts)
    sleep = Keyword.get(opts, :gate_sleep_ms, @default_gate_sleep_ms)

    case enter(project_id, gate_opts, attempts, sleep) do
      :ok ->
        try do
          fun.()
        after
          ProjectGate.leave(project_id, gate_opts)
        end

      :busy ->
        {:wait, :gate_busy, ProjectGate.retry_seconds()}
    end
  end

  defp enter(project_id, gate_opts, attempts, sleep) do
    case ProjectGate.enter(project_id, :exclusive, gate_opts) do
      :ok ->
        :ok

      {:busy, _reason} when attempts > 1 ->
        Process.sleep(sleep)
        enter(project_id, gate_opts, attempts - 1, sleep)

      {:busy, _reason} ->
        :busy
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
