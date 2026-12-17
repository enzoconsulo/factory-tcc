defmodule Factory.Queue.Worker.Walls do
  @moduledoc """
  The walls of a dispatch: outcomes that produced nothing to judge (quota, sandbox, unreadable
  output, a git failure of the integration, an exception inside a gate, a reviewer with no
  report). A wall sends the same job back to the queue without a transition or an attempt; the
  consecutive ones are counted per `{task_id, role}` in `:persistent_term`, under keys that
  carry `Factory.Queue.Worker`, and past each cap the task is judged or blocked instead.

  Part of `Factory.Queue.Worker`, which holds the job and the orchestration; the functions here
  are called by it and by its other parts, never from outside the queue.
  """

  require Logger

  alias Factory.Capacity
  alias Factory.Events
  alias Factory.Queue.Worker
  alias Factory.Queue.Worker.Judge
  alias Factory.Queue.Worker.Settle
  alias Factory.Tasks.Task

  # Consecutive unreadable-output walls the same job takes before falling through to judgement.
  @unreadable_output_wall_limit 3
  # How many walls in a row the integration may take (git failing on the rebase of the verifier,
  # `integrate/2` or the workspace; a main that moved under it): the next one blocks the task.
  @integration_retries 5

  # Counts the consecutive walls of the integration, per `{task_id, role}`, in the mould
  # of `retry_environment/4`: up to `@integration_retries` the job goes back to the queue; the
  # next one is `{:halt, motive}` (the caller blocks the task: no planner, no cycle, no model
  # step). Any outcome that is not such a wall zeroes it (`forget_integration_walls/2`).
  @doc false
  def integration_wall(task, role, seconds, motive) do
    key = integration_key(task.id, role)
    streak = :persistent_term.get(key, 0) + 1

    if streak <= @integration_retries do
      :persistent_term.put(key, streak)
      {:wall, seconds}
    else
      forget_integration_walls(task.id, role)

      {:halt,
       "the integration did not go through (#{@integration_retries} walls in a row): " <> motive}
    end
  end

  @doc false
  def halt_integration(task, motive) do
    _ = Settle.block(task, motive)
    Settle.sweep_worktrees(task, [])
    :ok
  end

  @doc false
  def forget_integration_walls(task_id, role) do
    _ = :persistent_term.erase(integration_key(task_id, role))
    :ok
  end

  defp integration_key(task_id, role),
    do: {Factory.Queue.Worker, :integration_walls, task_id, role}

  # An exception inside a gate (the verifier or the reviewer) is the factory's failure, never a
  # rejection of the delivery: it does not move the task, record a cycle or spend an attempt (the
  # builder would be handed the factory's stack as a defect). It is a counted wall, in the mold of
  # `retry_environment/4`: up to `@exception_walls` in a row the job runs again; the next blocks
  # the task, straight, without the planner. The builder keeps the old recovery: its exception
  # hands the work to `in_testing`.
  @exception_walls 2

  @doc false
  def recover_from_exception(task, role, exception, stacktrace) when role != :builder do
    report = Exception.format(:error, exception, stacktrace)
    Logger.error("queue: task #{task.id} (#{role}) raised inside its gate: " <> report)

    key = exception_key(task.id, role)
    streak = :persistent_term.get(key, 0) + 1
    summary = %{turns: 0, spent_usd: 0.0}

    if streak <= @exception_walls do
      :persistent_term.put(key, streak)
      emit_stop(task, {:wall, :error}, summary)
      {:wall, wait_seconds(:exception)}
    else
      forget_exception_walls(task.id, role)
      motive = "the #{role} raised: " <> exception_motive(exception, stacktrace)
      # The state is written; the job has nothing left to repeat (C6: `perform/1` had no clause
      # for the `{:blocked, motive}` this used to hand back, and Oban discarded the job).
      _ = Settle.block(task, motive)
      Settle.sweep_worktrees(task, [])
      emit_stop(task, :error, summary)
      :ok
    end
  end

  def recover_from_exception(task, role, exception, stacktrace) do
    report = Exception.format(:error, exception, stacktrace)

    Logger.error(
      "queue: task #{task.id} (#{role}) raised before completing the dispatch: " <> report
    )

    opts = [role: Atom.to_string(role), outcome: "error", report: report]

    case Worker.dispatch(task.id, :in_testing, opts) do
      {:ok, %Task{status: :blocked} = blocked} ->
        _ = Settle.exhausted(blocked, Judge.exhaustion_reason())
        :ok

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} (#{role}) did not leave its state after an exception: " <>
            inspect(reason)
        )
    end

    emit_stop(task, :error, %{turns: 0, spent_usd: 0.0})
    :reraise
  end

  # The message and the first three lines of the stack: the full stack stays in the log.
  defp exception_motive(exception, stacktrace) do
    frames =
      stacktrace
      |> Enum.take(3)
      |> Enum.map_join(
        "
",
        &("  " <> Exception.format_stacktrace_entry(&1))
      )

    Exception.message(exception) <> "
" <> frames
  end

  @doc false
  def forget_exception_walls(task_id, role) do
    _ = :persistent_term.erase(exception_key(task_id, role))
    :ok
  end

  defp exception_key(task_id, role), do: {Factory.Queue.Worker, :exception_walls, task_id, role}

  @doc false
  def emit_stop(task, outcome, summary) do
    Events.dispatch_stop(%{
      task_id: task.id,
      outcome: outcome,
      turns: summary.turns,
      spent_usd: summary.spent_usd
    })
  end

  # A wall only when the outcome IS `:error` and the reason is a quota hit, an unavailable
  # sandbox or unreadable provider output: the turn stopped before producing any work. A tool
  # call the CLI abandoned is a wall of the environment (`{:retry_environment, motive}`).
  @doc false
  def classify_outcome(%{outcome: :error, error_reason: reason}, task_id, role),
    do: classify_wall(reason, task_id, role)

  # Any other outcome is normal judgement and breaks the unreadable-output streak.
  def classify_outcome(_summary, task_id, role) do
    forget_walls(task_id, role)
    :judge
  end

  # Quota and sandbox: a legitimate wait with no cap, but they reset the unreadable streak.
  defp classify_wall({:quota, _reopens_at}, task_id, role) do
    forget_walls(task_id, role)
    :wall
  end

  defp classify_wall(:sandbox_unavailable, task_id, role) do
    forget_walls(task_id, role)
    :wall
  end

  defp classify_wall(:unreadable_output, task_id, role) do
    if count_wall(task_id, role) < @unreadable_output_wall_limit do
      :wall
    else
      forget_walls(task_id, role)
      :judge
    end
  end

  # A tool call whose answer never reached the CLI (FAB-305.4): what the session concluded was
  # built on a timeout, not on the tool's answer. The transport's, never the work's (FAB-405.5):
  # the dispatch runs again under the cap of `retry_environment/4`, then blocks, straight.
  defp classify_wall({:tool_transport, text}, task_id, role) do
    forget_walls(task_id, role)
    {:retry_environment, Settle.environment_motive(text)}
  end

  # A session cut by time (`:timeout`) or ended from outside (`:incomplete_stream`: the CLI died
  # mid-session) while the free memory is below the floor (FAB-503.7): the machine ran out, not
  # the work. A wall of the environment, under the cap of `retry_environment/4`, no attempt. The
  # same error with the machine at ease stays the work's, below.
  defp classify_wall(reason, task_id, role) when reason in [:timeout, :incomplete_stream] do
    forget_walls(task_id, role)

    case Capacity.machine_free_mb() do
      free when is_integer(free) ->
        if Capacity.below_floor?(free),
          do: {:retry_environment, Settle.environment_motive(starved_text(reason, free))},
          else: :judge

      :unknown ->
        :judge
    end
  end

  # An error that IS the work's (`:outside_confinement`, turn cap).
  defp classify_wall(_other, task_id, role) do
    forget_walls(task_id, role)
    :judge
  end

  defp starved_text(reason, free) do
    how = if reason == :timeout, do: "cut by its time limit", else: "ended from outside"

    "the session was #{how} with #{free} MB of free memory, below the machine's floor; " <>
      "it runs again when memory allows"
  end

  # The streak of consecutive unreadable-output walls, keyed by the same pair as the job's
  # `unique`. Increments and returns the new total.
  defp count_wall(task_id, role) do
    key = walls_key(task_id, role)
    total = :persistent_term.get(key, 0) + 1
    :persistent_term.put(key, total)
    total
  end

  defp forget_walls(task_id, role) do
    _ = :persistent_term.erase(walls_key(task_id, role))
    :ok
  end

  defp walls_key(task_id, role),
    do: {Factory.Queue.Worker, :unreadable_output_walls, task_id, role}

  # The verifier's command came back inconclusive because of the MACHINE, or a tool call of any
  # role was abandoned by the CLI (FAB-405.5): the same
  # job runs again — no transition, no cycle, no attempt — up to `@environment_retries` times in
  # a row for the same `{task_id, role}`; the next one blocks the task with a motive, straight,
  # without the planner (replanning does not fix an environment). Any other outcome resets the
  # streak (`finish/5`). The stop event still goes out, in the shape of a wall, so the autopilot
  # keeps counting the turn.
  @environment_retries 2

  @doc false
  def retry_environment(task, role, summary, motive) do
    key = environment_key(task.id, role)
    streak = :persistent_term.get(key, 0) + 1

    if streak <= @environment_retries do
      :persistent_term.put(key, streak)

      Logger.warning(
        "queue: task #{task.id} (#{role}) proved nothing because of the environment " <>
          "(#{streak}/#{@environment_retries}); the job runs again without judgement"
      )

      emit_stop(task, {:wall, :environment}, summary)
      {:wall, wait_seconds(:environment)}
    else
      forget_environment_walls(task.id, role)
      _ = Settle.block(task, motive)
      Settle.sweep_worktrees(task, [])
      emit_stop(task, summary.outcome, summary)
      :ok
    end
  end

  # A reviewer that closed its session with no verdict at all (no report, no conformance line, or
  # a turn cap / error) reviewed nothing, and "nothing found" is not approval. The same job
  # runs again — no transition, no attempt of the builder — up to `@reviewer_retries` times in a
  # row for the same `{task_id, role}`; the next one blocks the task with a motive. A review
  # that DID declare a verdict resets the streak (`finish_settled/6`). The streak has its own
  # key: `classify_outcome/3` erases the unreadable-output one on every normal outcome.
  @reviewer_retries 2

  @doc false
  def retry_reviewer(task, role, summary, motive) do
    key = reviewer_key(task.id, role)
    streak = :persistent_term.get(key, 0) + 1

    if streak <= @reviewer_retries do
      :persistent_term.put(key, streak)

      Logger.warning(
        "queue: task #{task.id} (#{role}) produced no review " <>
          "(#{streak}/#{@reviewer_retries}); the job runs again without judgement"
      )

      emit_stop(task, {:wall, :no_report}, summary)
      {:wall, wait_seconds(:no_report)}
    else
      forget_reviewer_walls(task.id, role)
      _ = Settle.block(task, motive)
      Settle.sweep_worktrees(task, [])
      emit_stop(task, summary.outcome, summary)
      :ok
    end
  end

  @doc false
  def forget_reviewer_walls(task_id, role) do
    _ = :persistent_term.erase(reviewer_key(task_id, role))
    :ok
  end

  defp reviewer_key(task_id, role), do: {Factory.Queue.Worker, :reviewer_walls, task_id, role}

  @doc false
  def forget_environment_walls(task_id, role) do
    _ = :persistent_term.erase(environment_key(task_id, role))
    :ok
  end

  defp environment_key(task_id, role),
    do: {Factory.Queue.Worker, :environment_walls, task_id, role}

  # No transition, no judgement, no cycle: only the stop event, so the turn's spend is not
  # lost, and `{:wall, seconds}` for `perform/1` to snooze.
  @doc false
  def hold(task, role, summary) do
    Logger.warning(
      "queue: task #{task.id} (#{role}) hit a wall (#{inspect(summary.error_reason)}); " <>
        "returned to the queue without judgement"
    )

    emit_stop(task, {:wall, summary.error_reason}, summary)
    {:wall, wait_seconds(summary.error_reason)}
  end

  @default_wait_after_wall_seconds 300
  @min_wait_after_wall_seconds 30
  @wait_after_unreadable_output_seconds 60

  # With a reopen time (quota), honour it with a floor; without one, use the default.
  @doc false
  def wait_seconds({:quota, %DateTime{} = reopens_at}) do
    reopens_at
    |> DateTime.diff(DateTime.utc_now(), :second)
    |> max(@min_wait_after_wall_seconds)
  end

  def wait_seconds(:unreadable_output), do: @wait_after_unreadable_output_seconds
  def wait_seconds(:environment), do: @wait_after_unreadable_output_seconds
  def wait_seconds(:exception), do: @wait_after_unreadable_output_seconds
  def wait_seconds(:no_report), do: @wait_after_unreadable_output_seconds
  def wait_seconds(_other), do: @default_wait_after_wall_seconds
end
