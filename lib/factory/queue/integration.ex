defmodule Factory.Queue.Integration do
  @moduledoc """
  The git side of verifying and integrating a LOT of tasks with one battery (`:worktree` only).

  The verifier of a task takes along the other tasks of the project that wait in `in_testing` and
  are decidable by the machine alone (`batch/3`). Their commits are chained, one task after the
  other, on the INTEGRATION BENCH: a worktree with a detached head (`bench_path/2`), one per
  project, created on first use and kept while the project has a task that is not terminal
  (`Factory.Queue.Workspace.sweep/2` removes it, `live/2` does not list it). The bench never holds
  work: every lot starts by putting it on the main (`start/3`), and what the `.gitignore` ignores
  (dependencies, build) stays, which is what keeps it warm.

  `chain/3` replays each task's commits on top of the bench's head with `git rebase --onto`,
  naming the commits by hash: the branch of a task is never moved. A conflict aborts that task's
  rebase and leaves it out of the chain, with the files (`chain/4` says when that is a verdict). `landed?/2` is the idempotence test: a
  task whose commits are already on the main (patch by patch) needs no battery.

  Nothing here changes the database or the main tree; the worker decides, and fast-forwards.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Criteria.Suite
  alias Factory.Milestone.Server
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Setup
  alias Factory.Queue.Workspace
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias Factory.Tools.Command
  alias Factory.Tracks

  @bench "_integration"
  @default_limit 8

  @type member :: %{code: String.t(), commit: String.t()}

  @doc "The name of the bench in the project's worktrees directory."
  @spec bench_code() :: String.t()
  def bench_code, do: @bench

  @doc "The most tasks of a lot: `opts[:verify_batch]`, else `config :factory, :verify_batch` (8)."
  @spec limit(keyword()) :: pos_integer()
  def limit(opts \\ []) do
    case Keyword.get(opts, :verify_batch) || Application.get_env(:factory, :verify_batch) do
      n when is_integer(n) and n >= 1 -> n
      _ -> @default_limit
    end
  end

  @doc "Where the project's bench lives."
  @spec bench_path(term(), keyword()) :: Path.t()
  def bench_path(project_id, wt_opts \\ []), do: Worktree.path(project_id, @bench, wt_opts)

  @doc """
  Whether the machine alone decides the verifier gate of `task`: software track, every criterion
  with a command, and the verifier agent not forced (`mode`). The same question as
  `Factory.Gates.Verifier.agent_needed?/3`, answered without running anything. `task` needs
  `:project` and `:criteria`.
  """
  @spec mechanical?(Task.t(), atom()) :: boolean()
  def mechanical?(task, mode) do
    mode != :always and Tracks.for_domain(task.project.domain) == :software and
      Enum.all?(task.criteria, &command?/1)
  end

  defp command?(%{command: command}), do: is_binary(command) and String.trim(command) != ""

  @doc """
  The tasks that may ride along with `task`: the other `in_testing` tasks of its project that are
  `mechanical?/2`, in the order they arrived there (their last update), at most `count`. Loaded
  with `:project`, `:specialist`, `:areas` and `:criteria`.
  """
  @spec companions(Task.t(), non_neg_integer(), atom()) :: [Task.t()]
  def companions(_task, 0, _mode), do: []

  def companions(task, count, mode) do
    Repo.all(
      from(t in Task,
        where: t.project_id == ^task.project_id and t.status == :in_testing and t.id != ^task.id,
        order_by: [asc: t.updated_at, asc: t.id],
        preload: [:project, :specialist, :areas, :criteria]
      )
    )
    |> Enum.filter(&mechanical?(&1, mode))
    |> Enum.take(count)
  end

  @doc """
  Puts the bench on the main: creates it if needed (its dependencies are set up on creation,
  `Factory.Queue.Setup`; `refresh_setup/3` keeps them in step with each lot), abandons any
  rebase a dead process left, then `checkout -f --detach` the main's head and `clean -fd` (ignored files stay). Returns `{:ok, bench, head}`, `head` being the main's
  commit the lot is built on.

  `guard` wraps the creation of the worktree (a function that receives the work as a function):
  the worker passes the project gate, so that a sweep, which sets aside any directory git does
  not know yet, never meets the half-made bench. Whatever it returns instead of the work's
  result (a busy gate) is returned as it is.
  """
  @spec start(Path.t(), term(), keyword(), (function() -> term())) ::
          {:ok, Path.t(), String.t()} | {:error, term()} | term()
  def start(root, project_id, wt_opts, guard \\ fn work -> work.() end) do
    with {:ok, head} <- git(root, ["rev-parse", "HEAD"]),
         {:ok, bench, outcome} <-
           guard.(fn -> Worktree.ensure_detached(root, project_id, @bench, head, wt_opts) end) do
      if outcome == :created,
        do: Setup.refresh(root, bench, @bench, Workspace.setup_opts(wt_opts, []))

      _ = git(bench, ["rebase", "--abort"])
      _ = Worktree.clear_stale_lock(bench, wt_opts)

      with {:ok, _} <- git(bench, ["checkout", "-f", "--detach", head]),
           {:ok, _} <- git(bench, ["clean", "-fd"]) do
        {:ok, bench, head}
      end
    end
  end

  @doc """
  Replays the commits of each task (`task/<code>`) on top of the bench's head, in order, with the
  conflict rule of the plain rebase (`Worktree.settle_rebase/2`: a conflict only in lockfiles keeps
  the version underneath and goes on). Each chained task carries `commit`, the bench's head right
  after it, and `count`, how many commits it brought (0 when they became empty).

  A task whose commits conflict with the ones chained before it is not judged by that: the same
  rebase is tried straight onto `main`. It conflicts there too, then it is `conflicts` (with the
  files of that attempt: a verdict); it applies there, then it is `deferred` (the conflict is with
  a neighbour that is not proven yet, so the task leaves the lot without a verdict and is verified
  in its own job). Both are left out and the chain goes on; the bench goes back to where it was.
  A git failure that is not a conflict is `{:error, reason}`.
  """
  @spec chain(Path.t(), Path.t(), String.t(), [String.t()]) ::
          {:ok,
           %{
             chained: [map()],
             conflicts: [%{code: String.t(), files: [Path.t()]}],
             deferred: [%{code: String.t(), files: [Path.t()]}],
             top: String.t()
           }}
          | {:error, term()}
  def chain(bench, root, main, codes) do
    initial = %{chained: [], conflicts: [], deferred: []}

    with {:ok, acc} <- chain_each(codes, bench, root, main, initial),
         {:ok, top} <- git(bench, ["rev-parse", "HEAD"]) do
      {:ok,
       %{
         chained: Enum.reverse(acc.chained),
         conflicts: Enum.reverse(acc.conflicts),
         deferred: Enum.reverse(acc.deferred),
         top: top
       }}
    end
  end

  defp chain_each([], _bench, _root, _main, acc), do: {:ok, acc}

  defp chain_each([code | rest], bench, root, main, acc) do
    case chain_one(code, bench, root, main) do
      {:ok, member} ->
        chain_each(rest, bench, root, main, %{acc | chained: [member | acc.chained]})

      {:conflict, files} ->
        left_out = %{code: code, files: files}
        chain_each(rest, bench, root, main, %{acc | conflicts: [left_out | acc.conflicts]})

      {:deferred, files} ->
        left_out = %{code: code, files: files}
        chain_each(rest, bench, root, main, %{acc | deferred: [left_out | acc.deferred]})

      {:error, _} = error ->
        error
    end
  end

  defp chain_one(code, bench, root, main) do
    branch = Worktree.branch(code)

    with {:ok, tip} <- git(root, ["rev-parse", "--verify", "refs/heads/" <> branch]),
         {:ok, base} <- git(root, ["merge-base", main, tip]),
         {:ok, onto} <- git(bench, ["rev-parse", "HEAD"]) do
      if tip == base do
        {:ok, %{code: code, commit: onto, count: 0}}
      else
        code |> replay(bench, onto, base, tip) |> against_main(bench, onto, main, base, tip)
      end
    end
  end

  # A conflict is a verdict only against the main. Behind other members of the chain it is not:
  # the same replay straight onto the main says whose it is.
  defp against_main({:conflict, _files} = conflict, _bench, onto, onto, _base, _tip), do: conflict

  defp against_main({:conflict, files}, bench, onto, main, base, tip) do
    case try_onto(bench, main, base, tip) do
      :clean -> restore(bench, onto, {:deferred, files})
      {:conflict, own} -> restore(bench, onto, {:conflict, own})
      {:error, _} = error -> error
    end
  end

  defp against_main(other, _bench, _onto, _main, _base, _tip), do: other

  defp try_onto(bench, main, base, tip) do
    case git(bench, ["rebase", "--onto", main, base, tip]) do
      {:ok, _} -> :clean
      {:error, {:git_failed, _} = failure} -> settled(Worktree.settle_rebase(bench, failure))
      error -> error
    end
  end

  defp settled(:ok), do: :clean
  defp settled({:error, {:conflict, files}}), do: {:conflict, files}
  defp settled(error), do: error

  defp restore(bench, onto, answer) do
    with {:ok, _} <- git(bench, ["checkout", "-f", "--detach", onto]), do: answer
  end

  defp replay(code, bench, onto, base, tip) do
    case git(bench, ["rebase", "--onto", onto, base, tip]) do
      {:ok, _} ->
        chained(code, bench, onto)

      {:error, {:git_failed, _} = failure} ->
        case Worktree.settle_rebase(bench, failure) do
          :ok -> chained(code, bench, onto)
          {:error, {:conflict, files}} -> restore(bench, onto, {:conflict, files})
          {:error, _} = error -> error
        end

      error ->
        error
    end
  end

  defp chained(code, bench, onto) do
    with {:ok, commit} <- git(bench, ["rev-parse", "HEAD"]),
         {:ok, count} <- git(bench, ["rev-list", "--count", onto <> ".." <> commit]) do
      {:ok, %{code: code, commit: commit, count: String.to_integer(count)}}
    end
  end

  @doc """
  Brings the bench's dependencies in step with the lockfiles of the TOP of the chain (`built`:
  `bench`, `head`, `top`), after the chain and before the lot's battery (FAB-503.5): a lockfile
  some task of the lot brought installs again; the same lockfile does nothing. The main's
  dependencies are shared only when no commit of the lot touches a manifest or a lockfile.
  """
  @spec refresh_setup(Path.t(), map(), keyword()) :: Setup.outcome()
  def refresh_setup(root, %{bench: bench, head: head, top: top}, wt_opts) do
    touched =
      case moved_paths(bench, head, top) do
        {:ok, paths} -> paths
        {:error, _} -> :unknown
      end

    Setup.refresh(root, bench, @bench, Workspace.setup_opts(wt_opts, touched))
  end

  @doc """
  Whether the work of `task/<code>` is already on the main: every commit it still has beyond the
  main is a patch the main holds (`git cherry` compares patches, so a rebased copy counts), or it
  has none left because the main holds the very same commits, and then the main must carry a
  commit of the task (`<code>: ...`) so that a branch with nothing built yet is not mistaken for
  one already integrated.
  """
  @spec landed?(Path.t(), String.t()) :: boolean()
  def landed?(root, code) do
    with {:ok, main} <- Worktree.main_branch(root),
         {:ok, output} <- git(root, ["cherry", main, Worktree.branch(code)]) do
      case lines(output) do
        [] -> task_commit_on?(root, main, code)
        lines -> Enum.all?(lines, &String.starts_with?(&1, "-"))
      end
    else
      _ -> false
    end
  end

  defp task_commit_on?(root, main, code) do
    case git(root, ["log", "--format=%s", "--fixed-strings", "--grep=" <> code <> ": ", main]) do
      {:ok, output} -> Enum.any?(lines(output), &String.starts_with?(&1, code <> ": "))
      _ -> false
    end
  end

  defp lines(output), do: String.split(output, ~r/\r?\n/, trim: true)

  @doc "The files that changed in the main between the commits `from` and `to`."
  @spec moved_paths(Path.t(), String.t(), String.t()) :: {:ok, [Path.t()]} | {:error, term()}
  def moved_paths(root, from, to) do
    with {:ok, output} <-
           git(root, ["-c", "core.quotepath=off", "diff", "--name-only", from <> ".." <> to]) do
      {:ok, String.split(output, ~r/\r?\n/, trim: true)}
    end
  end

  @doc """
  The criteria of a lot, run once. `lists` holds the criteria of each task (maps with `:text` and
  `:command`); the result is one list of results per task, in order, each followed by the
  project's suite result when there is one. A command that appears more than once runs once and
  its verdict serves all who declared it (`Factory.Criteria.run/3` mirrors it). The criteria
  marked `needs_app` run with the app up (`Factory.Milestone.Server.run_criteria/3`).
  """
  @spec run_criteria([[map()]], Path.t()) :: [[map()]]
  def run_criteria(lists, root) do
    flat = List.flatten(lists)
    with_suite = Suite.append(flat, root, detect: false)
    results = Server.run_criteria(with_suite, root)
    {own, suite} = Enum.split(results, length(flat))

    {per_task, _rest} =
      Enum.map_reduce(lists, own, fn list, remaining ->
        {mine, rest} = Enum.split(remaining, length(list))
        {mine ++ suite, rest}
      end)

    per_task
  end

  defp git(dir, args) do
    case Command.run(dir, "git", ["-c", "core.longpaths=true" | args]) do
      {:ok, %{code: 0, stdout: output}} -> {:ok, String.trim(output)}
      {:ok, result} -> {:error, {:git_failed, result}}
      error -> error
    end
  end
end
