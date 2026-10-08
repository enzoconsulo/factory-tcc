defmodule Factory.Queue.Worker do
  @moduledoc """
  The durable queue: enqueueing a job and changing the task's state happen in the SAME
  transaction, because both live in the same Postgres. A task can never be "in progress" with
  nobody running it: an `oban_jobs` row only disappears if the transaction that wrote it also
  rolls back the state change.

  `dispatch/3` grafts `Factory.Tasks.Transition.append/4` into an `Ecto.Multi` that also
  inserts the `Oban.Job`; `Factory.Tasks.Scheduler.role_by_status/0` decides WHICH role to
  enqueue. Jobs are unique per `{task_id, role}` among incomplete states with
  `period: :infinity`, so the same step can be enqueued again in a rework cycle once the
  previous job finished.

  `max_attempts: 1` is deliberate: retries belong to the rework ladder, which counts
  `attempts`. A blind Oban retry would spin the task without `attempts` ever rising. The only
  exception is `{:snooze, seconds}`: when a turn is interrupted by a quota hit or an
  unavailable sandbox, nothing was produced, so the task is neither judged nor transitioned and
  the SAME job is rescheduled without consuming an attempt. Errors that belong to the work
  (`:timeout`, `:outside_confinement`, the turn cap) are judged as usual.

  `perform/1` loads the task, marks `ready -> in_progress` for the builder, builds the initial
  message with `Factory.Dispatch.build/4` and the role's doctrine, starts the agent under
  `Factory.Agents.Supervisor` running `Factory.Agents.Loop.run/1`, and waits for either
  `{ref, :finished, result}` or the `:on_crash` message `{ref, :dead, reason}`. Then it judges
  by role, applies the transition through `dispatch/3` (recording cycle, dispatch, usages and
  the reports the agent sent via `report_result` during the loop) and emits
  `[:factory, :dispatch, :stop]`:

    * `builder` — not judged; the task moves on to `in_testing`.
    * `verifier` — the mechanical pass (`Factory.Criteria`) judged by
      `Factory.Gates.Verifier.judge/1`; approved goes to `in_review`, failed back to
      `in_progress`.
    * `reviewer` — conformance from the structured reports
      (`Factory.Gates.Reviewer.parse_conformance/1`); findings from both the reports and the
      agent's message text, deduplicated; judged by `Factory.Gates.Reviewer.judge/2`.

  A failed verifier or reviewer sends the task back to `in_progress` only while attempts remain;
  once `Factory.Rework.Ladder.max_attempts/0` is reached it goes to `blocked` instead, and no
  builder is enqueued. The same rule applies when the work raises before the agent answers: the
  task leaves its state through the destination a failed judgement would use, and the exception
  is re-raised so Oban still records it.
  """

  use Oban.Worker, queue: :builder, max_attempts: 1

  require Logger

  alias Ecto.Multi
  alias Factory.Agents.Loop
  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Agents.Tools, as: AgentTools
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.Criteria
  alias Factory.Dispatch
  alias Factory.Events
  alias Factory.Gates.Reviewer
  alias Factory.Gates.Verifier
  alias Factory.Provider
  alias Factory.Repo
  alias Factory.Rework.Ladder
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Tools.ReportResult

  @roles [:builder, :verifier, :reviewer]

  @doctrine_by_role %{
    builder: "builder.md",
    verifier: "verifier.md",
    reviewer: "reviewer.md"
  }

  @model "sonnet-5"
  @max_turns 30
  # Safety net only: the loop has its own caps and `:on_crash` covers death; this `receive`
  # must just not wait forever if both fail at once.
  @agent_wait :timer.minutes(30)

  @doc "The roles the queue knows — the same queues configured in `config :factory, Oban`."
  @spec roles() :: [atom()]
  def roles, do: @roles

  @doc """
  The job changeset for `task_id` in the given `role`, ready for `Oban.insert/3`. Unique per
  `{task_id, role}` among incomplete states.
  """
  @spec new_job(integer(), atom()) :: Ecto.Changeset.t()
  def new_job(task_id, role) when role in @roles do
    %{task_id: task_id, role: Atom.to_string(role)}
    |> new(
      queue: role,
      unique: [
        fields: [:args],
        keys: [:task_id, :role],
        states: Oban.Job.unique_states(:incomplete),
        period: :infinity
      ]
    )
  end

  @doc """
  Applies the state transition AND enqueues the job for the resulting role, in the SAME
  transaction. An error in either writes nothing.

  When the target state has no role (`:blocked`, `:cancelled`), only the transition is applied.
  Accepts the options of `Transition.apply/3` (`:role`, `:dispatch`, `:usages`, ...) plus
  `:oban` to select the Oban instance (defaults to the application's).
  """
  @spec dispatch(integer(), atom(), keyword()) :: {:ok, Task.t()} | {:error, term()}
  def dispatch(id, to, opts \\ []) do
    id
    |> build(to, opts)
    |> Repo.transaction()
    |> translate()
  end

  @doc """
  The `Ecto.Multi` of `dispatch/3`, not executed. Public so tests can inspect
  `changes_so_far` of a failed transaction.
  """
  @spec build(integer(), atom(), keyword()) :: Multi.t()
  def build(id, to, opts \\ []) do
    {oban, opts} = Keyword.pop(opts, :oban, Oban)

    id
    |> Transition.build(to, opts)
    |> maybe_enqueue(oban, to)
  end

  defp maybe_enqueue(multi, oban, to) do
    case Map.get(Scheduler.role_by_status(), to) do
      nil ->
        multi

      role ->
        Oban.insert(oban, multi, :job, fn %{task: task} -> new_job(task.id, role) end)
    end
  end

  defp translate({:ok, %{task: task}}), do: {:ok, task}

  defp translate({:error, step, %Ecto.Changeset{} = changeset, _done}),
    do: {:error, {:invalid, step, changeset}}

  defp translate({:error, _step, reason, _done}), do: {:error, reason}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"task_id" => task_id, "role" => role}}) do
    case execute(task_id, String.to_existing_atom(role)) do
      :ok -> :ok
      {:wall, seconds} -> {:snooze, seconds}
    end
  end

  @doc """
  The body of `perform/1`, with the role already an atom: starts the agent, judges and
  transitions. `role` is one of `roles/0`.

  Returns `{:wall, seconds}` when the turn was interrupted by something that is NOT the work
  (quota hit, unavailable sandbox); `perform/1` turns it into `{:snooze, seconds}`.
  """
  @spec execute(integer(), atom()) :: :ok | {:wall, pos_integer()}
  def execute(task_id, role) when role in @roles do
    Logger.info("queue: starting #{role} agent for task #{task_id}")

    task = load(task_id)
    _ = ensure_in_progress(task, role)

    Events.dispatch_start(%{task_id: task_id, role: role, model: @model})

    try do
      case run_agent(task, role) do
        {:finished, summary} ->
          if wall?(summary) do
            hold(task, role, summary)
          else
            finish(task, role, summary)
          end

        {:dead, reason} ->
          # Death in flight: the task stays `in_progress` (already dispatchable), so returning
          # to the queue needs no new transition, only the reason recorded.
          Events.dispatch_stop(%{
            task_id: task_id,
            outcome: {:dead, reason},
            turns: 0,
            spent_usd: 0.0
          })

          :ok
      end
    rescue
      # An exception BEFORE the agent answered (starting the agent) runs in the Oban job
      # process. Without this the job is discarded (`max_attempts: 1`) and the task stays where
      # it was, with nothing left to dispatch it again.
      exception ->
        recover_from_exception(task, role, exception, __STACKTRACE__)
        reraise exception, __STACKTRACE__
    end
  end

  defp load(task_id) do
    Task
    |> Repo.get!(task_id)
    |> Repo.preload([:project, :specialist, :areas, :criteria])
  end

  # Only the builder of a still `ready` task marks the start of execution (and spends the
  # attempt). Other roles, or a re-dispatch, leave the state alone until judgement.
  defp ensure_in_progress(%Task{status: :ready} = task, :builder) do
    {:ok, _} = Transition.apply(task, :in_progress)
    :ok
  end

  defp ensure_in_progress(_task, _role), do: :ok

  defp run_agent(task, role) do
    owner = self()
    ref = make_ref()
    messages = [%{role: :user, content: initial_message(task, role)}]

    # In-memory collector for `report_result` calls: the `cycles` row only exists at the END
    # of the dispatch. It lives and dies with this dispatch.
    {:ok, collector} = ReportResult.start_collector()

    function = fn ->
      result =
        Loop.run(
          root: task.project.path,
          model: @model,
          role: Atom.to_string(role),
          messages: messages,
          max_turns: @max_turns,
          tools: tools_for(task, role, collector)
        )

      send(owner, {ref, :finished, result})
    end

    on_crash = fn _task_id, reason -> send(owner, {ref, :dead, reason}) end

    {:ok, _pid} = AgentSupervisor.start_agent(task.id, role, function, on_crash: on_crash)

    result =
      receive do
        {^ref, :finished, {:ok, summary}} -> {:finished, attach_reports(summary, collector)}
        {^ref, :dead, reason} -> {:dead, reason}
      after
        @agent_wait -> {:dead, :no_response}
      end

    ReportResult.stop_collector(collector)
    result
  end

  defp attach_reports(summary, collector),
    do: Map.put(summary, :reports, ReportResult.reports(collector))

  # `role in @roles` is always known to the catalog, so `{:ok, _}` is an assertion.
  defp tools_for(task, role, collector) do
    {:ok, tools} =
      AgentTools.build(
        Atom.to_string(role),
        task.project.path,
        task.areas,
        collector
      )

    tools
  end

  defp initial_message(task, role) do
    {:ok, prefix} = Dispatch.build(task, role, doctrine_for(role), model: @model)
    Enum.map_join(prefix.blocks, "\n\n", & &1.text)
  end

  defp doctrine_for(role) do
    file = Map.fetch!(@doctrine_by_role, role)

    :factory
    |> Application.app_dir("priv")
    |> Path.join("doctrine/#{file}")
    |> File.read!()
  end

  defp finish(task, role, summary) do
    {to, gate_reason} = judge(role, task, summary)

    opts = [
      role: Atom.to_string(role),
      outcome: to_string(gate_reason),
      report: cycle_report(role, summary),
      dispatch: %{
        provider: inspect(Provider.configured()),
        model: @model,
        turns: summary.turns
      },
      usages: usages_to_record(summary)
    ]

    case dispatch(task.id, to, opts) do
      {:ok, _} ->
        emit_stop(task, summary.outcome, summary)

      {:error, reason} ->
        # The target transition became illegal while the agent was in flight (the task was
        # blocked or cancelled) and the whole transaction rolled back, usages included.
        # Emitting the stop event anyway keeps the measured spend in telemetry.
        Logger.warning(
          "queue: end of task #{task.id} (#{role}) did not apply the transition to " <>
            "#{to}: #{inspect(reason)}; emitting stop with outcome :error to keep the spend"
        )

        emit_stop(task, :error, summary)
    end

    :ok
  end

  defp emit_stop(task, outcome, summary) do
    Events.dispatch_stop(%{
      task_id: task.id,
      outcome: outcome,
      turns: summary.turns,
      spent_usd: summary.spent_usd
    })
  end

  # A wall only when the outcome IS `:error` and the reason is a quota hit or an unavailable
  # sandbox: the turn stopped before producing any work.
  defp wall?(%{outcome: :error, error_reason: reason}), do: wall_reason?(reason)
  defp wall?(_summary), do: false

  defp wall_reason?({:quota, _reopens_at}), do: true
  defp wall_reason?(:sandbox_unavailable), do: true
  defp wall_reason?(_other), do: false

  # No transition, no judgement, no cycle: only the stop event, so the turn's spend is not
  # lost, and `{:wall, seconds}` for `perform/1` to snooze.
  defp hold(task, role, summary) do
    Logger.warning(
      "queue: task #{task.id} (#{role}) hit a wall (#{inspect(summary.error_reason)}); " <>
        "returned to the queue without judgement"
    )

    emit_stop(task, {:wall, summary.error_reason}, summary)
    {:wall, wait_seconds(summary.error_reason)}
  end

  @default_wait_after_wall_seconds 300
  @min_wait_after_wall_seconds 30

  # With a reopen time (quota), honour it with a floor; without one, use the default.
  defp wait_seconds({:quota, %DateTime{} = reopens_at}) do
    reopens_at
    |> DateTime.diff(DateTime.utc_now(), :second)
    |> max(@min_wait_after_wall_seconds)
  end

  defp wait_seconds(_other), do: @default_wait_after_wall_seconds

  defp judge(:builder, _task, _summary), do: {:in_testing, :end_turn}

  defp judge(:verifier, task, _summary) do
    verdict =
      task.criteria
      |> Enum.map(&%{text: &1.text, command: &1.command, checked: false, implicit: false})
      |> Criteria.run(task.project.path)
      |> Verifier.judge()

    {if_approved(verdict.approved, :in_review, task), verdict.reason}
  end

  # The same formatted reports feed conformance and findings; `Enum.uniq/1` makes a finding
  # repeated in both sources count once.
  defp judge(:reviewer, task, summary) do
    reports = ReportResult.format_reports(Map.get(summary, :reports, []))
    conformance = Reviewer.parse_conformance(reports)

    findings =
      Enum.uniq(
        Reviewer.parse_findings(agent_report(summary)) ++ Reviewer.parse_findings(reports)
      )

    verdict = Reviewer.judge(conformance, findings)
    {if_approved(verdict.approved, :done, task), verdict.reason}
  end

  defp if_approved(true, target, _task), do: target

  # Attempts exhausted: block instead of going back to `in_progress`; `maybe_enqueue/3` enqueues
  # nothing because `blocked` has no role.
  defp if_approved(false, _target, task) do
    if task.attempts >= Ladder.max_attempts(), do: :blocked, else: :in_progress
  end

  # Where an exception takes the task is the same destination a failed judgement uses for the
  # role, including blocking once attempts are exhausted.
  defp error_destination(:builder, _task), do: :in_testing
  defp error_destination(:verifier, task), do: if_approved(false, :in_progress, task)
  defp error_destination(:reviewer, task), do: if_approved(false, :in_progress, task)

  defp recover_from_exception(task, role, exception, stacktrace) do
    report = Exception.format(:error, exception, stacktrace)

    Logger.error(
      "queue: task #{task.id} (#{role}) raised before completing the dispatch: " <> report
    )

    opts = [role: Atom.to_string(role), outcome: "error", report: report]

    case dispatch(task.id, error_destination(role, task), opts) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} (#{role}) did not leave its state after an exception: " <>
            inspect(reason)
        )
    end

    emit_stop(task, :error, %{turns: 0, spent_usd: 0.0})
  end

  # What the engine observed, merged with what the agent reported via `report_result`.
  defp cycle_report(role, summary) do
    system =
      "Role #{role}: loop ended with #{summary.outcome} after #{summary.turns} turn(s); " <>
        "estimated spend US$ #{summary.spent_usd}."

    case ReportResult.format_reports(Map.get(summary, :reports, [])) do
      "" -> system
      agent_report -> system <> "\n\n---\n\n" <> agent_report
    end
  end

  defp agent_report(summary) do
    summary.messages
    |> Enum.filter(&(&1.role == :assistant))
    |> Enum.flat_map(fn %{content: blocks} -> List.wrap(blocks) end)
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", &(&1[:text] || ""))
  end

  defp usages_to_record(summary) do
    summary.usages
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {reported, turn} ->
      # `dispatch_id: 0` is a placeholder; `Transition` replaces it with the real id.
      case CostUsage.to_record(@model, reported, dispatch_id: 0, turn: turn) do
        {:ok, record} -> [record]
        {:error, _reason} -> []
      end
    end)
  end
end
