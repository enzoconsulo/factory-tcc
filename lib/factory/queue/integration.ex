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
  naming the commits by hash: the branch of a task is never moved. A commit the bench already
  holds as a patch drops out, as it does in the plain rebase. A conflict aborts that task's
  rebase and leaves it out of the chain, with the files (`chain/4` says when that is a verdict).
  `landed?/2` is the idempotence test: a task whose commits are already on the main (patch by
  patch), taken there by the verifier's gate (`record/4`) and with no commit of the task after
  that, needs no battery. Work that reached the main any other way (built in `:shared`, where the
  builder commits straight to it) goes to the battery.

  The main receives a task at the verifier's gate, before the reviewer reads it: `record/4` keeps
  which of the main's commits are the task's, and `undo/3` prepares the revert the main takes when
  the reviewer refuses the task (R-W2).

  Nothing here changes the database or the main tree; the worker decides, and fast-forwards.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Criteria.Suite
  alias Factory.Milestone.Server
  alias Factory.Publishing.Worktree
  alias Factory.Queue.Inheritance
  alias Factory.Queue.Setup
  alias Factory.Queue.Workspace
  alias Factory.Repo
  alias Factory.Tasks.Task
  alias Factory.Tools.Command
  alias Factory.Tracks

  @bench "_integration"
  @refused "refs/factory/refused/"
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
      _ =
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

  The upstream of each replay is the commit it lands on, not the fork point: git then leaves out
  the commits whose patch is already there. Two substitutes of one replanned task each carry a
  copy of the work the original left (`Factory.Queue.Inheritance`); the copy of the second one
  drops out behind the first, instead of conflicting with what the first changed in it.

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
        code |> replay(bench, onto, tip) |> against_main(bench, onto, main, tip)
      end
    end
  end

  # A conflict is a verdict only against the main. Behind other members of the chain it is not:
  # the same replay straight onto the main says whose it is.
  defp against_main({:conflict, _files} = conflict, _bench, onto, onto, _tip), do: conflict

  defp against_main({:conflict, files}, bench, onto, main, tip) do
    case try_onto(bench, main, tip) do
      :clean -> restore(bench, onto, {:deferred, files})
      {:conflict, own} -> restore(bench, onto, {:conflict, own})
      {:error, _} = error -> error
    end
  end

  defp against_main(other, _bench, _onto, _main, _tip), do: other

  defp try_onto(bench, main, tip) do
    case git(bench, ["rebase", "--onto", main, main, tip]) do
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

  # `onto` is also the upstream: the commits replayed are the ones `tip` has beyond it (the same
  # as beyond the fork point, the bench descending from the main), less the ones whose patch
  # `onto` already holds.
  defp replay(code, bench, onto, tip) do
    case git(bench, ["rebase", "--onto", onto, onto, tip]) do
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
  has none left because the main holds the very same commits. In both cases the main must also
  carry a commit of the task itself (`<code>: ...`): a branch with nothing built yet is not one
  already integrated, and neither is a substitute whose only commit is the copy of its original's
  work (`Factory.Queue.Inheritance`) that a sibling took to the main under the sibling's code.
  That one goes to the battery: its copy drops out of the chain and its criteria run.

  And it must be the verifier's gate that took the work there (R-W10): `record/4` wrote the task's
  range, its `to` is still in the main's history, and the main has no commit of the task after
  it. In `:shared` the builder commits straight to the main, with no record; a project built
  there and verified in `:worktree` has branches level with the main, and a fix committed in the
  shared tree after a record is not what the gate verified. Both go to the battery. So does a
  fall between the fast-forward and the record: one battery more, never an approval without one.
  The record is read only when the rest already holds.
  """
  @spec landed?(Path.t(), String.t()) :: boolean()
  def landed?(root, code) do
    with {:ok, main} <- Worktree.main_branch(root),
         {:ok, output} <- git(root, ["cherry", main, Worktree.branch(code)]) do
      output
      |> lines()
      |> Enum.all?(&String.starts_with?(&1, "-")) and task_commit_on?(root, main, code) and
        gate_integrated?(root, main, code)
    else
      _ -> false
    end
  end

  defp task_commit_on?(root, range, code) do
    case git(root, ["log", "--format=%s", "--fixed-strings", "--grep=" <> code <> ": ", range]) do
      {:ok, output} -> Enum.any?(lines(output), &String.starts_with?(&1, code <> ": "))
      _ -> false
    end
  end

  # The gate's record of the task stands: written, still in the main, nothing of the task after.
  defp gate_integrated?(root, main, code) do
    case recorded(root, code, "to") do
      {:ok, to} ->
        ancestor?(root, to, main) and not task_commit_on?(root, to <> ".." <> main, code)

      :none ->
        false
    end
  end

  defp lines(output), do: String.split(output, ~r/\r?\n/, trim: true)

  @doc """
  Records, right after the main fast-forwarded, which of its commits are the task's: `from` is the
  main's head before them and `to` the task's last one (`refs/factory/integrated/<code>/from` and
  `/to`, shared by every worktree). The integration happens at the verifier's gate, BEFORE the
  reviewer reads the work; `undo/3` reads these refs when the reviewer refuses it (R-W2). A task
  integrated again (its rework) overwrites them.
  """
  @spec record(Path.t(), String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def record(root, code, from, to) do
    with {:ok, _} <- git(root, ["update-ref", integrated_ref(code, "from"), from]),
         {:ok, _} <- git(root, ["update-ref", integrated_ref(code, "to"), to]) do
      :ok
    end
  end

  @doc "Forgets the range `record/4` wrote for `code` (its work is out of the main again)."
  @spec forget(Path.t(), String.t()) :: :ok
  def forget(root, code) do
    Enum.each(["from", "to"], fn side ->
      _ = git(root, ["update-ref", "-d", integrated_ref(code, side)])
    end)

    :ok
  end

  @doc """
  Prepares, in the task's own tree (`tree`, on `task/<code>`), the undoing of the task's work the
  main received at the verifier's gate (`record/4`), for the worker to fast-forward the main to,
  under the project gate:

    * `revert`: a commit on top of the main's head that brings every path outside `_management/`
      back to `from` (the files the task added are removed). It is made as a revert is, with a
      3-way merge: the inverse of the task's range, built on `to`, replayed onto the main's head.
      `_management/` is left alone: since the integration the system wrote there (task markdown,
      reports), and that history is not the task's work.
    * `base`: one commit after `revert` that applies the refused work again (`<code>: ...`).
      The branch `task/<code>` is left there, so the rework starts from a main without the
      refused code and has that code, explicitly, as its base. Integrated again, the main
      receives `base` and the fixes together.

  A substitute of a replanned task gives back only what it built. When the first commit of its
  range is the copy of its original's work (`Factory.Queue.Inheritance`: the subject that module
  writes for `code`, and `code` adopted), the range undone starts AFTER that commit: `revert`,
  `base` and `range` are about the commits that follow it. The inherited work entered the main
  once, with the first sibling integrated, and is what the other siblings stand on since (their
  copy of it dropped out); taking it back would pull the ground from under them.

  `:none` when there is nothing to undo: no range recorded (`:shared`, never integrated), a main
  that no longer descends from `to`, a range that touched only `_management/`, or a substitute
  that brought nothing but the inherited work (the tree is not touched).
  `{:conflict, files, range}` when the replay onto the main conflicts (a later task changed the
  same lines): the tree goes back to where it was and nothing moved. Any other git failure is
  `{:error, reason}`, the tree also put back.

  Also in the answer: `head`, the main's head the revert was built on (the main may fast-forward to
  `revert` only while it is still there), and `tip`, where the tree was before (`put_back/2`).
  Nothing here moves the main: the worker proves `revert` first (`prove/2`, R-W2b).
  """
  @spec undo(Path.t(), Path.t(), String.t()) ::
          {:ok,
           %{
             revert: String.t(),
             base: String.t(),
             range: String.t(),
             head: String.t(),
             tip: String.t()
           }}
          | {:conflict, [Path.t()], String.t()}
          | :none
          | {:error, term()}
  def undo(root, tree, code) do
    with {:ok, from} <- recorded(root, code, "from"),
         {:ok, to} <- recorded(root, code, "to"),
         {:ok, head} <- git(root, ["rev-parse", "HEAD"]),
         true <- ancestor?(root, to, head),
         {:ok, from} <- past_inheritance(root, code, from, to),
         true <- from != to,
         {:ok, tip} <- git(tree, ["rev-parse", "HEAD"]) do
      range = short(root, from) <> ".." <> short(root, to)

      tree
      |> inverse_onto(code, from, to, head)
      |> with_base(tree, code)
      |> undone(tree, tip, range)
      |> with_heads(head, tip)
    else
      false -> :none
      :none -> :none
      {:error, _} = error -> error
    end
  end

  # Where the task's own commits start: after the first commit of `from..to` when that one is the
  # inheritance of `code` (by its subject AND the ref of the adoption, never by position alone).
  defp past_inheritance(root, code, from, to) do
    with {:ok, commits} <- git(root, ["rev-list", "--reverse", from <> ".." <> to]),
         [first | _] <- lines(commits),
         {:ok, subject} <- git(root, ["log", "-1", "--format=%s", first]) do
      if Inheritance.subject?(code, subject) and Inheritance.adopted?(root, code),
        do: {:ok, first},
        else: {:ok, from}
    else
      [] -> {:ok, from}
      error -> error
    end
  end

  defp with_base({:ok, revert}, tree, code) do
    with {:ok, base} <- reapply(tree, code), do: {:ok, revert, base}
  end

  defp with_base(other, _tree, _code), do: other

  defp undone({:ok, revert, base}, _tree, _tip, range),
    do: {:ok, %{revert: revert, base: base, range: range}}

  defp undone({:conflict, files}, tree, tip, range) do
    _ = put_back(tree, tip)
    {:conflict, files, range}
  end

  defp undone(other, tree, tip, _range) do
    _ = put_back(tree, tip)
    other
  end

  defp with_heads({:ok, undone}, head, tip), do: {:ok, Map.merge(undone, %{head: head, tip: tip})}
  defp with_heads(other, _head, _tip), do: other

  @doc """
  Runs the project's suite (`ci.json`, stage `tests`) on the commit `revert` in the task's `tree`,
  checked out detached, and puts the tree back on the branch it was on: the main the revert would
  leave behind, tested before it is the main (R-W2b). Only the suite: the refused task's own
  criteria would fail by definition. `{:ok, []}` when the project declares no suite.
  """
  @spec prove(Path.t(), String.t()) :: {:ok, [map()]} | {:error, term()}
  def prove(tree, revert) do
    with {:ok, branch} <- git(tree, ["rev-parse", "--abbrev-ref", "HEAD"]),
         {:ok, _} <- git(tree, ["checkout", "-q", "--detach", revert]) do
      try do
        {:ok, [] |> Suite.append(tree, detect: false) |> Server.run_criteria(tree)}
      after
        _ = git(tree, ["checkout", "-q", "-f", branch])
      end
    end
  end

  @doc "Puts the task's `tree` back at `tip`, the commit it was on before `undo/3`."
  @spec put_back(Path.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def put_back(tree, tip) do
    _ = git(tree, ["rebase", "--abort"])
    _ = git(tree, ["revert", "--abort"])
    git(tree, ["reset", "-q", "--hard", tip])
  end

  @doc """
  Forgets every ref of `code` (the range `record/4` wrote and the mark `mark_refused/2` put):
  a task that completed leaves none (R-W2b).
  """
  @spec release(Path.t(), String.t()) :: :ok
  def release(root, code) do
    _ = git(root, ["update-ref", "-d", @refused <> code])
    forget(root, code)
  end

  @doc """
  The codes whose work the main holds although the reviewer refused it (`mark_refused/2`), sorted.
  `[]` when there is none, or `root` is not a repository.
  """
  @spec refused(Path.t()) :: [String.t()]
  def refused(root) do
    case git(root, ["for-each-ref", "--format=%(refname)", @refused]) do
      {:ok, output} ->
        output |> lines() |> Enum.map(&String.replace_prefix(&1, @refused, "")) |> Enum.sort()

      _ ->
        []
    end
  end

  @doc "Marks the main's commit `to` as holding work the reviewer refused (`refs/factory/refused/<code>`)."
  @spec mark_refused(Path.t(), String.t()) :: :ok | {:error, term()}
  def mark_refused(root, code) do
    with {:ok, to} <- recorded(root, code, "to"),
         {:ok, _} <- git(root, ["update-ref", @refused <> code, to]) do
      :ok
    else
      :none -> :ok
      error -> error
    end
  end

  defp integrated_ref(code, side), do: "refs/factory/integrated/" <> code <> "/" <> side

  defp recorded(root, code, side) do
    case git(root, ["rev-parse", "--verify", "--quiet", integrated_ref(code, side)]) do
      {:ok, hash} when hash != "" -> {:ok, hash}
      _ -> :none
    end
  end

  defp ancestor?(root, commit, head) do
    match?({:ok, _}, git(root, ["merge-base", "--is-ancestor", commit, head]))
  end

  defp short(root, hash) do
    case git(root, ["rev-parse", "--short", hash]) do
      {:ok, short} -> short
      _ -> hash
    end
  end

  # The inverse of `from..to` outside `_management/`, as one commit on `to`, then replayed onto
  # the main's head: the 3-way merge of a `git revert`, without the files the system owns.
  defp inverse_onto(tree, code, from, to, head) do
    paths = ["--", ".", ":(exclude)_management"]

    with {:ok, _} <- git(tree, ["reset", "-q", "--hard", to]),
         {:ok, _} <- git(tree, ["restore", "--source=" <> from, "--staged", "--worktree" | paths]),
         {:ok, staged} <- git(tree, ["diff", "--cached", "--name-only"]) do
      commit_inverse(staged, tree, code, to, head)
    end
  end

  defp commit_inverse("", _tree, _code, _to, _head), do: :none

  defp commit_inverse(_staged, tree, code, to, head) do
    message = "Revert #{code}: the reviewer refused it"
    with {:ok, _} <- git(tree, ["commit", "-q", "-m", message]), do: replay_onto(tree, to, head)
  end

  defp replay_onto(tree, to, head) do
    case git(tree, ["rebase", "--onto", head, to]) do
      {:ok, _} -> replayed(tree, head)
      {:error, {:git_failed, _}} = failure -> replay_failed(tree, failure)
      error -> error
    end
  end

  # A replay that left nothing: the main has the revert already (a retry after a fall).
  defp replayed(tree, head) do
    case git(tree, ["rev-parse", "HEAD"]) do
      {:ok, ^head} -> :none
      {:ok, revert} -> {:ok, revert}
      error -> error
    end
  end

  defp replay_failed(tree, failure) do
    conflicted = git(tree, ["diff", "--name-only", "--diff-filter=U"])
    _ = git(tree, ["rebase", "--abort"])

    case conflicted do
      {:ok, files} when files != "" -> {:conflict, lines(files)}
      _ -> failure
    end
  end

  defp reapply(tree, code) do
    message = "#{code}: reapply the refused work as the base of its rework"

    with {:ok, _} <- git(tree, ["revert", "--no-commit", "HEAD"]),
         {:ok, _} <- git(tree, ["commit", "-q", "-m", message]) do
      git(tree, ["rev-parse", "HEAD"])
    end
  end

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
