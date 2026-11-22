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

  `perform/1` loads the task, marks `ready -> in_progress` for the builder, starts the agent
  under `Factory.Agents.Supervisor` running `Factory.Agents.Loop.run/1` with the task as its
  initial message, and waits for either `{ref, :finished, result}` or the `:on_crash` message
  `{ref, :dead, reason}`. Then it judges by role and applies the transition through
  `dispatch/3` (recording cycle, dispatch, usages and the reports the agent sent via
  `report_result` during the loop):

    * `builder` — not judged; the task moves on to `in_testing`.
    * `verifier` — the mechanical pass (`Factory.Criteria`) judged by
      `Factory.Gates.Verifier.judge/1`; approved goes to `in_review`, failed back to
      `in_progress`.
    * `reviewer` — conformance from the structured reports
      (`Factory.Gates.Reviewer.parse_conformance/1`); findings from both the reports and the
      agent's message text, deduplicated; judged by `Factory.Gates.Reviewer.judge/2`.

  The builder's dispatch asks `Factory.Rework.Ladder.next_step/1` when `attempts >= 1`: the
  reinforced model (id from `config :factory, :models`), no specialist on `:switch_specialist`,
  and the turn cap and focus files from `Factory.Rework.Diagnosis` over the last failed gate's
  report. `{:stop, _}` (round cap) takes the task out of the round with no transition.
  `dispatches.model` records the model actually used.

  A failed verifier or reviewer sends the task back to `in_progress` only while attempts remain;
  once `Factory.Rework.Ladder.max_attempts/0` is reached it goes to `blocked` instead, and no
  builder is enqueued. The same rule applies when the work raises before the agent answers: the
  task leaves its state through the destination a failed judgement would use, and the exception
  is re-raised so Oban still records it.
  """

  use Oban.Worker, queue: :builder, max_attempts: 1

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi
  alias Factory.Agents.Loop
  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.Criteria
  alias Factory.Gates.Reviewer
  alias Factory.Gates.Verifier
  alias Factory.Planner
  alias Factory.Provider
  alias Factory.Repo
  alias Factory.Rework.Diagnosis
  alias Factory.Rework.Ladder
  alias Factory.Rework.Policy
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Team
  alias Factory.Team.Resolution
  alias Factory.Tools.ReportResult

  @roles [:builder, :verifier, :reviewer]

  # Fallback for `config :factory, :models` (concrete model id per role and ladder tier). The
  # ladder only says `:base | :reinforced`; this is where it becomes an id. Only the builder is
  # reinforced: verifier and reviewer keep their own model.
  @default_models %{
    builder: %{base: "sonnet-5", reinforced: "opus-5"},
    verifier: %{base: "sonnet-5", reinforced: "sonnet-5"},
    reviewer: %{base: "sonnet-5", reinforced: "sonnet-5"}
  }
  @max_turns 30
  @round_window_hours 6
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
  @spec execute(integer(), atom(), keyword()) :: :ok | {:wall, pos_integer()}
  def execute(task_id, role, opts \\ []) when role in @roles do
    Logger.info("queue: starting #{role} agent for task #{task_id}")

    task = load(task_id)

    case plan(task, role, opts) do
      {:stop, reason} ->
        # No next dispatch (round cap, or the ladder is at its end): the task leaves the round
        # as it is — no transition, no failure.
        Logger.warning("queue: task #{task_id} (#{role}) left the round: #{inspect(reason)}")
        :ok

      {:ok, plan} ->
        _ = ensure_in_progress(task, role)
        run_and_judge(task, role, plan)
    end
  end

  defp run_and_judge(task, role, plan) do
    task_id = task.id

    try do
      case run_agent(task, role, plan) do
        {:finished, summary} ->
          if wall?(summary) do
            hold(task, role, summary)
          else
            finish(task, role, summary, plan)
          end

        {:dead, reason} ->
          # Death in flight: the task stays `in_progress` (already dispatchable), so returning
          # to the queue needs no new transition, only the reason recorded.
          Logger.warning(
            "queue: #{role} agent of task #{task_id} died (#{inspect(reason)}); " <>
              "returned to the queue"
          )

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

  # How this dispatch runs: model, turn cap, message and a note for the cycle report. Only the
  # builder asks the ladder; a first run (`attempts == 0`) gets the base model and the whole
  # task. `attempts` is read here, never written (only `Transition` writes it).
  defp plan(task, :builder, opts) do
    finished = finished_runs(task)

    situation = %{
      replanned_from: task.replanned_from_id,
      dispatches_in_round:
        Keyword.get_lazy(opts, :dispatches_in_round, fn -> dispatches_in_round(task) end),
      specialists_used: specialists_used(task, finished)
    }

    case Ladder.next_step(Map.put(situation, :attempts, finished)) do
      {:stop, reason} -> {:stop, reason}
      {:ok, _decision} when finished == 0 -> {:ok, first_plan(task, :builder)}
      {:ok, %{step: step}} when step in [:replan, :block] -> {:stop, step}
      {:ok, decision} -> {:ok, rework_plan(task, decision, finished)}
    end
  end

  defp plan(task, role, _opts), do: {:ok, first_plan(task, role)}

  defp first_plan(task, role) do
    %{model: model_for(role, :base), max_turns: @max_turns, message: message(task), note: nil}
  end

  defp rework_plan(task, decision, finished) do
    policy = Diagnosis.diagnose(last_failure(task), Keyword.put([], :attempts, finished))
    resolution = resolve_specialist(task, decision)

    %{
      model: model_for(:builder, decision.model),
      max_turns: policy.turns,
      message: Policy.for_dispatch(policy) <> "\n\n" <> message(task),
      note: "Ladder: #{decision.step} (#{decision.reason}). #{describe(resolution)}"
    }
  end

  # `attempts` counts builder HAND-OFFS: it already includes the run in flight (a rework
  # transition into `in_progress` spends it). The ladder reasons about runs that FINISHED and
  # failed, so a task in `in_progress` has `attempts - 1` of them; the 1st dispatch of a
  # `ready` task has none. Feeding the raw counter made cycle 2 look like the 2nd failure and
  # cycle 3 look exhausted.
  defp finished_runs(%Task{status: :in_progress} = task), do: max(task.attempts - 1, 0)
  defp finished_runs(_task), do: 0

  # A "round" does not exist in the Oban queue, so it is a time window: dispatches RECORDED for
  # the task in the last `@round_window_hours`. A quota wall (snooze) records no dispatch, so
  # a task that only hit a wall never fills the cap; old dispatches age out, so the task is
  # never stuck for good. A legitimate task has at most 9 (3 cycles x 3 roles).
  defp dispatches_in_round(%Task{id: task_id}) do
    since = DateTime.add(DateTime.utc_now(), -@round_window_hours * 3600, :second)

    Repo.one(
      from d in Dispatch,
        join: c in Cycle,
        on: c.id == d.cycle_id,
        where: c.task_id == ^task_id and d.inserted_at >= ^since,
        select: count(d.id)
    )
  end

  @doc "The concrete model id the ladder tier (`:base | :reinforced`) maps to for `role`."
  @spec model_for(atom(), :base | :reinforced) :: String.t()
  def model_for(role, tier) do
    models = Application.get_env(:factory, :models, @default_models)
    by_role = Map.get(models, role) || Map.fetch!(@default_models, role)
    Map.get(by_role, tier) || Map.fetch!(by_role, :base)
  end

  # The specialist is dropped (generic reinforced builder) only on `:switch_specialist`.
  defp resolve_specialist(_task, %{specialist: :generic_reinforced}),
    do: Resolution.resolve(:builder, nil, [])

  defp resolve_specialist(task, _decision), do: Team.resolve(task, :builder)

  defp describe(%Resolution{specialist: nil}), do: "Specialist: none (generic builder)."
  defp describe(%Resolution{specialist: s}), do: "Specialist: #{s.identifier}."

  # Every builder run so far used the task's specialist: the switch is what ends that.
  defp specialists_used(%Task{specialist_id: nil}, _finished), do: []

  defp specialists_used(task, finished) do
    identifier =
      case Team.resolve(task, :builder) do
        %Resolution{specialist: %{identifier: identifier}} -> identifier
        _other -> nil
      end

    List.duplicate(identifier, finished)
  end

  # The failure of the last gate (verifier or reviewer), read from its recorded report.
  defp last_failure(task) do
    cycle =
      Repo.one(
        from c in Cycle,
          where: c.task_id == ^task.id and c.role in ["verifier", "reviewer"],
          order_by: [desc: c.id],
          limit: 1
      )

    report = if cycle, do: cycle.report || "", else: ""

    %{
      findings: Reviewer.parse_findings(report),
      conformance: Reviewer.parse_conformance(report),
      goal: task.goal || task.title
    }
  end

  defp load(task_id) do
    Task
    |> Repo.get!(task_id)
    |> Repo.preload([:project, :criteria])
  end

  # Only the builder of a still `ready` task marks the start of execution (and spends the
  # attempt). Other roles, or a re-dispatch, leave the state alone until judgement.
  defp ensure_in_progress(%Task{status: :ready} = task, :builder) do
    {:ok, _} = Transition.apply(task, :in_progress)
    :ok
  end

  defp ensure_in_progress(_task, _role), do: :ok

  defp run_agent(task, role, plan) do
    owner = self()
    ref = make_ref()
    messages = [%{role: :user, content: plan.message}]

    # In-memory collector for `report_result` calls: the `cycles` row only exists at the END
    # of the dispatch. It lives and dies with this dispatch.
    {:ok, collector} = ReportResult.start_collector()

    function = fn ->
      result =
        Loop.run(
          root: task.project.path,
          model: plan.model,
          role: Atom.to_string(role),
          messages: messages,
          max_turns: plan.max_turns,
          tools: tools_for(collector)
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

  # The agent's tool here is `report_result`, bound to this dispatch's collector.
  defp tools_for(collector) do
    %{"report_result" => fn args, _root -> ReportResult.append(collector, args) end}
  end

  defp message(task) do
    ["#{task.code}: #{task.title}", task.goal]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  defp finish(task, role, summary, plan) do
    {to, gate_reason} = judge(role, task, summary)

    opts = [
      role: Atom.to_string(role),
      outcome: to_string(gate_reason),
      report: cycle_report(role, summary, plan),
      dispatch: %{
        provider: inspect(Provider.configured()),
        model: plan.model,
        turns: summary.turns
      },
      usages: usages_to_record(summary, plan.model)
    ]

    case dispatch(task.id, to, opts) do
      {:ok, %Task{status: :blocked} = blocked} ->
        _ = exhausted(blocked, exhaustion_reason())
        :ok

      {:ok, _} ->
        :ok

      {:error, reason} ->
        # The target transition became illegal while the agent was in flight (the task was
        # blocked or cancelled) and the whole transaction rolled back, usages included.
        Logger.warning(
          "queue: end of task #{task.id} (#{role}) did not apply the transition to " <>
            "#{to}: #{inspect(reason)}; spend of the dispatch: US$ #{summary.spent_usd}"
        )
    end

    :ok
  end

  # A wall only when the outcome IS `:error` and the reason is a quota hit or an unavailable
  # sandbox: the turn stopped before producing any work.
  defp wall?(%{outcome: :error, error_reason: reason}), do: wall_reason?(reason)
  defp wall?(_summary), do: false

  defp wall_reason?({:quota, _reopens_at}), do: true
  defp wall_reason?(:sandbox_unavailable), do: true
  defp wall_reason?(_other), do: false

  # No transition, no judgement, no cycle: only `{:wall, seconds}` for `perform/1` to snooze.
  defp hold(task, role, summary) do
    Logger.warning(
      "queue: task #{task.id} (#{role}) hit a wall (#{inspect(summary.error_reason)}); " <>
        "returned to the queue without judgement"
    )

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

  defp exhaustion_reason, do: "exhausted the #{Ladder.max_attempts()} cycles"

  @doc """
  THE decision for a task that cannot go on — the one place where "what now?" is answered,
  whatever stopped it (cycles exhausted, spend above the redispatch cap).

    * no `replanned_from` -> the planner splits it (`Factory.Planner.replan/3`): the original is
      cancelled and 2 to 4 substitutes are born, in one transaction. Returns
      `{:replanned, substitutes}`;
    * already the result of a replan (self-correction happens once per lineage), or the
      planner's answer was refused (invalid JSON, wrong size, provider error) -> `blocked`
      with the motive recorded in a `ladder` cycle, nothing else written. Returns
      `{:blocked, motive}`.

  `reason` says why the task stopped; the planner receives it with the cycle reports.
  Option `:planner` carries the options of `Factory.Planner.replan/3`.
  """
  @spec exhausted(Task.t(), String.t(), keyword()) ::
          {:replanned, [Task.t()]} | {:blocked, String.t()}
  def exhausted(%Task{} = task, reason, opts \\ []) do
    if task.replanned_from_id in [nil, ""] do
      case replan(task, reason, Keyword.get(opts, :planner, [])) do
        {:ok, %{tasks: substitutes}} ->
          Logger.warning("queue: task #{task.code} replanned into #{length(substitutes)} tasks")
          {:replanned, substitutes}

        {:error, error} ->
          block(task, "#{reason}; replanning refused: #{inspect(error)}")
      end
    else
      block(task, "#{reason}; it is already the result of a replan: once per lineage")
    end
  end

  # Never raises: a crash in the planner must end as a block with a motive, not as a task
  # left half-way.
  defp replan(task, reason, planner_opts) do
    Planner.replan(task, reason, planner_opts)
  rescue
    exception -> {:error, {:crashed, Exception.message(exception)}}
  end

  defp block(task, motive) do
    attrs = [role: "ladder", outcome: "blocked", report: motive]

    case task.status do
      :blocked ->
        Repo.insert(
          Cycle.changeset(%Cycle{}, %{
            task_id: task.id,
            number: max(task.attempts, 1),
            role: "ladder",
            outcome: "blocked",
            report: motive
          }),
          on_conflict: :nothing
        )

      _other ->
        Transition.apply(task, :blocked, attrs)
    end

    Logger.warning("queue: task #{task.code} blocked: #{motive}")
    {:blocked, motive}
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
      {:ok, %Task{status: :blocked} = blocked} ->
        _ = exhausted(blocked, exhaustion_reason())
        :ok

      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} (#{role}) did not leave its state after an exception: " <>
            inspect(reason)
        )
    end
  end

  # What the engine observed, merged with what the agent reported via `report_result`.
  defp cycle_report(role, summary, plan) do
    system =
      "Role #{role}: loop ended with #{summary.outcome} after #{summary.turns} turn(s); " <>
        "estimated spend US$ #{summary.spent_usd}. Model: #{plan.model}." <>
        if(plan.note, do: " " <> plan.note, else: "")

    reported = ReportResult.format_reports(Map.get(summary, :reports, []))

    # Findings the reviewer wrote only in its message must survive into the cycle row: the next
    # rework diagnoses from it.
    from_text =
      if role == :reviewer do
        summary
        |> agent_report()
        |> Reviewer.parse_findings()
        |> Enum.map(&Reviewer.format/1)
        |> Enum.reject(&String.contains?(reported, &1))
        |> Enum.join("\n")
      else
        ""
      end

    [system, reported, from_text]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n---\n\n")
  end

  defp agent_report(summary) do
    summary.messages
    |> Enum.filter(&(&1.role == :assistant))
    |> Enum.flat_map(fn %{content: blocks} -> List.wrap(blocks) end)
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", &(&1[:text] || ""))
  end

  defp usages_to_record(summary, model) do
    summary.usages
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {reported, turn} ->
      # `dispatch_id: 0` is a placeholder; `Transition` replaces it with the real id.
      case CostUsage.to_record(model, reported, dispatch_id: 0, turn: turn) do
        {:ok, record} -> [record]
        {:error, _reason} -> []
      end
    end)
  end
end
