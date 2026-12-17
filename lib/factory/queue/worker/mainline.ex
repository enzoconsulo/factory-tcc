defmodule Factory.Queue.Worker.Mainline do
  @moduledoc """
  The main line in `:worktree` isolation: rebasing the task's branch on the main, integrating
  an approved task by fast-forward under the project gate, catching up with a main that moved,
  and reverting from the main the commits of a task the reviewer refused.

  Part of `Factory.Queue.Worker`, which holds the job and the orchestration; the functions here
  are called by it and by its other parts, never from outside the queue.
  """

  require Logger

  alias Factory.Publishing.Worktree
  alias Factory.Queue.Integration
  alias Factory.Queue.Worker.Lots
  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Queue.Worker.Walls
  alias Factory.Queue.Workspace
  alias Factory.Tools.Command

  # `:worktree` integration: how often the main may be caught up with before giving up, and the
  # waits for a main that moved in a way that needs a new verification (a wall) or for git failing.
  @integration_attempts 3
  @integration_wall_seconds 5
  @integration_error_wall_seconds 30
  # The integration insists on the gate for ~120 s (240 x 500 ms) before giving up: waiting there
  # is free, going back to the queue costs a whole battery.
  @integration_gate_attempts 240

  @doc false
  def integration_wall_seconds, do: @integration_wall_seconds

  @doc false
  def integration_error_wall_seconds, do: @integration_error_wall_seconds

  @doc false
  def integration_gate_attempts, do: @integration_gate_attempts

  @doc false
  def rebase_on_main(task, opts) do
    case Keyword.fetch(opts, :main_root) do
      :error ->
        :ok

      {:ok, main_root} ->
        wt_opts = Workspace.worktree_opts(opts)

        case Worktree.rebase(main_root, task.project_id, task.code, wt_opts) do
          # A good rebase does not zero the integration wall count: only a settled outcome does
          # (`finish_settled/7`), or a fast-forward that keeps failing would never reach the cap.
          {:ok, _rebased} ->
            :ok

          {:error, {:conflict, files}} ->
            {:conflict,
             integration_failure(
               main_root,
               "conflict with the main in: " <> Enum.join(files, ", ")
             )}

          {:error, reason} ->
            Logger.warning(
              "queue: task #{task.id} - the rebase on the main failed: #{inspect(reason)}"
            )

            Walls.integration_wall(
              task,
              :verifier,
              @integration_wall_seconds,
              "the rebase on the main failed: " <> inspect(reason)
            )
        end
    end
  end

  @doc false
  def integration_failure(main_root, output) do
    %{
      text: "integrates with the main branch",
      command: "git rebase " <> main_name(main_root),
      state: :failed,
      refusal: nil,
      class: :delivery,
      rerun: false,
      implicit: true,
      output: output,
      exit_status: 1,
      mirror: false
    }
  end

  @doc false
  def main_name(main_root) do
    case Worktree.main_branch(main_root) do
      {:ok, name} -> name
      _ -> "main"
    end
  end

  # An approved verification is only approved once the task is ON the main: with the gate in
  # exclusive mode, the loose management files are committed and the main fast-forwards to the
  # task's branch (already rebased and verified). The main moves under the verifier by management
  # commits, and in code too: a reviewer's refusal reverts the main from the reviewer's queue
  # (R-W2b). Moved only in `_management/`, the branch is rebased again and the fast-forward retried
  # without verifying again. Moved in code, the verdict was paid for the task's tree, so it is kept
  # ONCE per job (`@reprove_rounds`), out of the gate: a main that moved in files the task changes
  # is a wall; otherwise the mechanical pass runs again on the rebased branch and, landing where the
  # verdict saw it criterion by criterion, the fast-forward is tried once more, with no new
  # session. Every other way of not getting through is a wall counted by `counted_wall/2`.
  @reprove_rounds 1

  @doc false
  def integrate(task, opts) do
    {:ok, main_root} = Keyword.fetch(opts, :main_root)
    opts = Keyword.put_new(opts, :gate_attempts, @integration_gate_attempts)
    integrate_round(task, main_root, opts, 0)
  end

  defp integrate_round(task, main_root, opts, round) do
    # `:integration_attempts` is a seam for tests: how many catch-ups before giving up.
    attempts = Keyword.get(opts, :integration_attempts, @integration_attempts)

    result =
      Workspace.exclusively(task.project_id, opts, fn ->
        Worktree.clear_stale_lock(main_root, Workspace.worktree_opts(opts))

        with :ok <- Workspace.sync_management(main_root),
             {:ok, from} <- Lots.main_head(main_root),
             {:ok, hash} <- fast_forward(main_root, task, Workspace.worktree_opts(opts), attempts) do
          record_range(main_root, task.code, from, hash)
          {:ok, hash}
        end
      end)

    case result do
      {:ok, hash} when round == 0 ->
        {:ok, "Integrated into #{main_name(main_root)}: `#{hash}`"}

      {:ok, hash} ->
        {:ok,
         "Integrated into #{main_name(main_root)}: `#{hash}` (the main had moved in code " <>
           "outside the task's files: rebased and the mechanical pass repeated, no new session)"}

      {:wait, :gate_busy, seconds} ->
        {:wall, seconds}

      {:moved, paths} when round < @reprove_rounds ->
        reprove(task, main_root, opts, round, paths)

      {:moved, paths} ->
        counted_wall(
          task,
          "the main moved in code again while the mechanical pass was repeated: " <>
            Enum.join(paths, ", ")
        )

      :exhausted ->
        counted_wall(
          task,
          "the main kept moving in management files: #{attempts} catch-ups did not reach it"
        )

      {:error, reason} ->
        Logger.warning("queue: task #{task.id} - the integration failed: #{inspect(reason)}")

        Walls.integration_wall(
          task,
          :verifier,
          @integration_error_wall_seconds,
          "the integration failed: " <> inspect(reason)
        )
    end
  end

  # The main moved in code (`moved`) since the verified rebase. Crossing the task's own files, the
  # verdict is of a tree that no longer exists; apart from them, the rebase and the mechanical pass
  # the next job would run for free say whether it still stands.
  defp reprove(task, main_root, opts, round, moved) do
    case crossing(main_root, task.code, moved) do
      {:ok, []} ->
        repeat_pass(task, main_root, opts, round)

      {:ok, crossed} ->
        counted_wall(
          task,
          "the main moved in files the task changes: " <> Enum.join(crossed, ", ")
        )

      {:error, reason} ->
        counted_wall(task, "the files the task changes could not be read: " <> inspect(reason))
    end
  end

  defp crossing(main_root, code, moved) do
    branch = Worktree.branch(code)

    with {:ok, fork} <- merge_base(main_root, branch),
         {:ok, changed} <- Integration.moved_paths(main_root, fork, branch) do
      {:ok, Enum.filter(moved, &(&1 in changed))}
    end
  end

  defp merge_base(main_root, branch) do
    case Command.run(main_root, "git", ["merge-base", "HEAD", branch]) do
      {:ok, %{code: 0, stdout: out}} -> {:ok, String.trim(out)}
      other -> {:error, other}
    end
  end

  # The battery slot of always, out of the gate (R-W2b: the proof outside, the fast-forward inside).
  # A git failure of the rebase was already counted by `rebase_on_main/2` and is counted once more
  # here: it only reaches the cap one wall sooner.
  defp repeat_pass(task, main_root, opts, round) do
    case MechanicalPass.mechanical_pass(task, :verifier, opts) do
      {:halt, motive} ->
        {:halt, motive}

      {:wall, _seconds} ->
        counted_wall(task, "the mechanical pass could not be repeated on the moved main")

      {:retried, _note, results, _opts} ->
        same_verdict(task, main_root, opts, round, results)

      results ->
        same_verdict(task, main_root, opts, round, results)
    end
  end

  defp same_verdict(task, main_root, opts, round, results) do
    if states(results) == states(Keyword.get(opts, :mechanical) || []) do
      integrate_round(task, main_root, opts, round + 1)
    else
      counted_wall(
        task,
        "the mechanical pass on the moved main is not the one the verdict judged: " <>
          Enum.map_join(results, ", ", &"`#{&1.command}` #{&1.state}")
      )
    end
  end

  defp states(results), do: Enum.map(results, &{&1.command, &1.state})

  # A wall of the integration that is not git failing (the main moved under it): counted against
  # the cap of `Walls.integration_wall/4` like git's, and logged, so it neither repeats a paid
  # verification without end nor goes unseen. The lot counts it on its lead.
  @doc false
  def counted_wall(task, motive) do
    Logger.warning("queue: task #{task.id} - the integration hit a wall: " <> motive)
    Walls.integration_wall(task, :verifier, @integration_wall_seconds, motive)
  end

  # Which of the main's commits are the task's, for a reviewer that refuses it (`revert/2`). A
  # range that cannot be written only warns: the task is on the main all the same.
  @doc false
  def record_range(main_root, code, from, to) do
    case Integration.record(main_root, code, from, to) do
      :ok ->
        :ok

      error ->
        Logger.warning(
          "queue: #{code} - the integrated range could not be recorded (a refusal will not " <>
            "revert it): #{inspect(error)}"
        )
    end
  end

  # The main receives a task at the verifier's gate (`integrate/2`), before the reviewer reads it.
  # A reviewer that refuses it takes the task's commits back out of the main (R-W2), and the main
  # still has one writer that only advances with the battery green (R-W2b):
  #
  #   1. under the exclusive gate, the revert is made in the task's tree (`Integration.undo/3`) on
  #      top of the main's head; nothing moves;
  #   2. out of the gate, holding the battery slot, the project's suite runs on that revert
  #      (`Integration.prove/2`): the main it would leave behind was never tested;
  #   3. green, under the gate: the main fast-forwards to it if its head is still the one the
  #      revert was built on; moved only in `_management/`, the revert is made again and lands
  #      without a new battery (the rule of `catch_up/4`); moved in code, ONE more round.
  #
  # Anything else (red, inconclusive, the gate or the slot not free in time, git failing, the
  # main moving twice) leaves the main as it is, marked (`refs/factory/refused/<code>`, read by
  # `Factory.Delivery.check/1`), and the tree back where it was, so the rework starts from the
  # code the main holds; a revert that conflicts with later work ends the same way. The reviewer's
  # session already ran: the verdict is settled in this job, never a wall that pays it again.
  @revert_rounds 2

  @doc false
  def revert(task, opts) do
    {:ok, main_root} = Keyword.fetch(opts, :main_root)
    opts = Keyword.put_new(opts, :gate_attempts, @integration_gate_attempts)
    revert_round(task, main_root, opts, 1, nil)
  end

  defp revert_round(task, main_root, opts, round, tip) do
    undo = fn -> Integration.undo(main_root, task.project.path, task.code) end

    case under_gate(task, main_root, opts, undo) do
      {:ok, undone} ->
        tip = tip || undone.tip

        case prove_revert(task, undone, opts) do
          :green -> land_revert(task, main_root, opts, round, tip, undone)
          {:unproven, why} -> keep_refused(task, main_root, tip, why)
        end

      other ->
        revert_settled(task, main_root, tip, other)
    end
  end

  # `fun` under the exclusive gate, after the loose management files are committed on the main.
  defp under_gate(task, main_root, opts, fun) do
    Workspace.exclusively(task.project_id, opts, fn ->
      Worktree.clear_stale_lock(main_root, Workspace.worktree_opts(opts))
      with :ok <- Workspace.sync_management(main_root), do: fun.()
    end)
  end

  defp prove_revert(task, %{revert: revert}, opts) do
    case MechanicalPass.with_battery(task, opts, fn ->
           Integration.prove(task.project.path, revert)
         end) do
      {:ok, results} -> proven(results)
      {:wall, _seconds} -> {:unproven, "the battery slot did not come free in time"}
      {:error, reason} -> {:unproven, "git failed setting up the proof: " <> inspect(reason)}
    end
  end

  defp proven(results) do
    case Enum.reject(results, &(&1.state == :passed)) do
      [] ->
        :green

      unproven ->
        {:unproven, "the suite did not pass on the main without the task:\n" <> tails(unproven)}
    end
  end

  @revert_tail_lines 20

  defp tails(results), do: Enum.map_join(results, "\n", &tail/1)

  defp tail(result) do
    output =
      result
      |> Map.get(:output, "")
      |> to_string()
      |> String.split(~r/\r?\n/)
      |> Enum.take(-@revert_tail_lines)
      |> Enum.join("\n")
      |> String.trim()

    line = "- `#{result.command}` -> #{result.state}"
    if output == "", do: line, else: line <> "\n```\n" <> output <> "\n```"
  end

  defp land_revert(task, main_root, opts, round, tip, undone) do
    landed =
      under_gate(task, main_root, opts, fn ->
        with {:ok, now} <- Lots.main_head(main_root), do: land_on(main_root, task, undone, now)
      end)

    case landed do
      :moved when round < @revert_rounds ->
        revert_round(task, main_root, opts, round + 1, tip)

      :moved ->
        keep_refused(
          task,
          main_root,
          tip,
          "the main moved in code while the revert was being proven, #{round} times"
        )

      other ->
        revert_settled(task, main_root, tip, other)
    end
  end

  defp land_on(main_root, task, %{head: head} = undone, head),
    do: fast_forward_revert(main_root, task, undone)

  defp land_on(main_root, task, %{head: head}, now) do
    if Lots.management_only?(main_root, head, now),
      do: redo_revert(main_root, task),
      else: :moved
  end

  # The main moved only in management files: the revert, already proven, is made again on top.
  defp redo_revert(main_root, task) do
    case Integration.undo(main_root, task.project.path, task.code) do
      {:ok, undone} -> fast_forward_revert(main_root, task, undone)
      other -> other
    end
  end

  defp fast_forward_revert(main_root, task, %{revert: revert, base: base, range: range}) do
    with {:ok, hash} <- Worktree.fast_forward(main_root, task.code, revert) do
      Integration.forget(main_root, task.code)
      main = main_name(main_root)

      {:reverted,
       "Reverted from #{main}: `#{hash}` (the reviewer refused `#{range}`; the suite passed " <>
         "on the revert); the rework starts from `#{base}`, which applies the refused work " <>
         "again on top of #{main}."}
    end
  end

  defp revert_settled(_task, _main_root, _tip, {:reverted, note}), do: {:ok, note}
  defp revert_settled(_task, _main_root, _tip, :none), do: {:ok, nil}

  defp revert_settled(task, main_root, tip, {:conflict, files, range}) do
    main = main_name(main_root)
    _ = Integration.mark_refused(main_root, task.code)
    _ = if tip, do: Integration.put_back(task.project.path, tip)

    {:ok,
     "The revert of `#{range}` conflicts on #{main} in: #{Enum.join(files, ", ")}; #{main} " <>
       "keeps the refused work (marked `refs/factory/refused/#{task.code}`) and the rework " <>
       "starts from it."}
  end

  defp revert_settled(task, main_root, tip, {:wait, :gate_busy, _seconds}),
    do: keep_refused(task, main_root, tip, "the project gate did not come free in time")

  defp revert_settled(task, main_root, tip, {:error, reason}) do
    Logger.warning("queue: task #{task.id} - the revert failed: #{inspect(reason)}")
    keep_refused(task, main_root, tip, "git failed: " <> inspect(reason))
  end

  # Without proof the main stays and the mark holds; the tree goes back to `tip`, the code the main
  # has, where the rework starts.
  defp keep_refused(task, main_root, tip, why) do
    main = main_name(main_root)
    _ = Integration.mark_refused(main_root, task.code)
    _ = if tip, do: Integration.put_back(task.project.path, tip)

    {:ok,
     "The revert of the refused work was not proven, so #{main} keeps it (marked " <>
       "`refs/factory/refused/#{task.code}`) and the rework starts from it: " <> why}
  end

  defp fast_forward(main_root, task, wt_opts, attempts) do
    case Worktree.fast_forward(main_root, task.code) do
      {:ok, hash} ->
        {:ok, hash}

      {:error, :not_fast_forward} when attempts > 0 ->
        catch_up(main_root, task, wt_opts, attempts)

      {:error, :not_fast_forward} ->
        :exhausted

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp catch_up(main_root, task, wt_opts, attempts) do
    with {:ok, paths} <- Worktree.ahead_paths(main_root, task.code),
         true <- Enum.all?(paths, &String.starts_with?(&1, "_management/")),
         {:ok, _} <- Worktree.rebase(main_root, task.project_id, task.code, wt_opts) do
      fast_forward(main_root, task, wt_opts, attempts - 1)
    else
      false -> moved_in_code(main_root, task)
      error -> error
    end
  end

  # The main moved in more than management files: the paths, for the motive.
  defp moved_in_code(main_root, task) do
    case Worktree.ahead_paths(main_root, task.code) do
      {:ok, paths} -> {:moved, paths}
      error -> error
    end
  end
end
