defmodule Factory.Queue.Worker.Plan do
  @moduledoc """
  How a dispatch runs: model, turn cap, message and the note for the cycle report. The builder
  asks `Factory.Rework.Ladder` from the second attempt on, within the round's redispatch
  budget; the specialist, the last failed gate and a blocker the task declared are read here.

  Part of `Factory.Queue.Worker`, which holds the job and the orchestration; the functions here
  are called by it and by its other parts, never from outside the queue.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Autopilot.History
  alias Factory.Criteria
  alias Factory.Criteria.FailureClass
  alias Factory.Dispatch
  alias Factory.Gates.Reviewer
  alias Factory.Management.Paths
  alias Factory.Queue.Worker.Judge
  alias Factory.Queue.Worker.Session
  alias Factory.Queue.Worker.Settle
  alias Factory.Queue.Workspace
  alias Factory.Repo
  alias Factory.Rework.Diagnosis
  alias Factory.Rework.Ladder
  alias Factory.Rework.Policy
  alias Factory.Rework.Rejection
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Dispatch, as: DispatchRow
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Team
  alias Factory.Team.Resolution
  alias Factory.Tracks

  # Fallback for `config :factory, :models` (concrete model id per role and ladder tier). The
  # ladder only says `:base | :reinforced`; this is where it becomes an id. Only the builder is
  # reinforced: verifier and reviewer keep their own model. A role may also carry `generic:`,
  # its model on the generic track (absent = `base`): the verifier's agent only sees what the
  # mechanical pass left (FAB-305.8), cheap-model work on the software track; on the generic
  # track it judges against a rubric, and a cheap judgement there is a false approval.
  @default_models %{
    builder: %{base: "sonnet-5", reinforced: "opus-5"},
    verifier: %{base: "haiku-4.5", reinforced: "haiku-4.5", generic: "sonnet-5"},
    reviewer: %{base: "sonnet-5", reinforced: "sonnet-5"}
  }
  # Fallback for `config :factory, :visual_foundation_globs` (`visual_foundation?/1`).
  @foundation_note "visual foundation: strong model on the first run"
  @default_foundation_globs ~w(**/tokens/** tokens/** **/tailwind* tailwind* **/theme* **/*.css
                               **/layout* **/components/ui/** **/styles* **/colors*
                               **/palette* **/typography*)
  @max_turns 30
  @granted "areas_granted"
  @round_window_hours 6
  @round_wait_floor_seconds 60

  # How this dispatch runs: model, turn cap, message and a note for the cycle report. Only the
  # builder asks the ladder; a first run (`attempts == 0`) gets the base model and the whole
  # task. `attempts` is read here, never written (only `Transition` writes it).
  @doc false
  def plan(task, :builder, opts) do
    finished = finished_runs(task)

    situation = %{
      replanned_from: task.replanned_from_id,
      dispatches_in_round:
        Keyword.get_lazy(opts, :dispatches_in_round, fn -> dispatches_in_round(task) end),
      specialists_used: specialists_used(task, finished)
    }

    with :ok <- check_redispatch_budget(task),
         step <- Ladder.next_step(Map.put(situation, :attempts, finished)) do
      plan_from_step(task, step, finished, opts)
    end
  end

  def plan(task, role, opts), do: {:ok, first_plan(task, role, opts)}

  # A task being dispatched AGAIN (`attempts >= 1`) must fit in its own cap — checked only
  # here, before anything starts, so no dispatch in flight is ever cut. A task over its cap
  # is blocked: left `in_progress` with no job it would keep the autopilot waiting forever.
  defp check_redispatch_budget(task) do
    case redispatch_check(task) do
      :ok ->
        :ok

      {:stop, reason} ->
        # Spend is a sign of SIZE like exhausted cycles: same decision (`exhausted/3`), so a
        # task never replanned is split instead of left to a human.
        # The motive quotes the pilot's cap, so it is written BEFORE the transition: the event
        # of `blocked` can make the pilot decide (and stop) before this process reads it.
        motive = Judge.budget_motive(task)

        _ =
          with {:ok, blocked} <- Transition.apply(task, :blocked) do
            Settle.exhausted(blocked, motive)
          end

        # The stop event is emitted once, by `execute/3`, for every `{:stop, _}` of the plan.
        {:stop, reason}
    end
  end

  # The first run (zero attempts) is not a redispatch: nothing to check.
  defp redispatch_check(task) when task.attempts == 0, do: :ok
  defp redispatch_check(task), do: History.check_redispatch(task)

  defp plan_from_step(task, step, finished, opts) do
    case step do
      {:stop, reason} -> {:stop, reason}
      {:ok, _decision} when finished == 0 -> {:ok, first_plan(task, :builder, opts)}
      {:ok, %{step: step}} when step in [:replan, :block] -> {:stop, step}
      {:ok, decision} -> {:ok, rework_plan(task, decision, finished, opts)}
    end
  end

  defp first_plan(task, role, opts) do
    foundation? = role == :builder and visual_foundation?(task)
    tier = if foundation?, do: :reinforced, else: :base
    model = model_for(role, tier, Tracks.for_domain(task.project.domain))

    planned = Dispatch.plan_entries(task, role: role)
    message_for = counted(&Session.initial_message(&1, role, model, planned), opts)

    with_message(
      %{
        model: model,
        max_turns: @max_turns,
        message_for: message_for,
        entries: planned,
        note: if(foundation?, do: @foundation_note)
      },
      task,
      opts
    )
  end

  # The message is built ONCE per dispatch, where the dispatch runs (FAB-503.9). `:shared`: here,
  # from the project root, as always. `:worktree`: not here; `Factory.Queue.Worker.plan_in/4`
  # builds it in the task's own tree, before any reader (`Session.run_or_skip/5`) sees the plan.
  defp with_message(plan, task, opts) do
    {message, doctrine} =
      if Workspace.isolation(opts) == :worktree,
        do: {nil, nil},
        else: plan.message_for.(task)

    Map.merge(plan, %{message: message, doctrine: doctrine})
  end

  # `opts[:message_built]` (a seam for tests) hears the root of every message built.
  defp counted(message_for, opts) do
    case Keyword.get(opts, :message_built) do
      nil ->
        message_for

      heard ->
        fn task ->
          heard.(task.project.path)
          message_for.(task)
        end
    end
  end

  # The visual foundation (FAB-405.7): the look is DECIDED once, in the task that lays the tokens,
  # the page shell and the base components, and the other screens copy it, so that first run goes
  # on the builder's reinforced model. Read from the code, with no field the planner marks: in a
  # project with `DESIGN.md`, a CANDIDATE is a task whose areas match `:visual_foundation_globs`
  # and that has at least one dependency (FAB-405.8): the scaffold depends on nothing and also
  # carries `globals.css` and `layout.tsx`, but it is mechanical, and the doctrine has the first
  # screen task depend on it. The foundation is the candidate of LOWEST code among the
  # not-finished ones, while no lower candidate is `done`; "lowest" is the order of the whole code
  # (`code_key/1`), so the substitutes of a replan (T-005b, T-005c) are not each the foundation
  # (FAB-405.8, R-Z11). A project whose only screen-area task
  # is the root stays on base. Only the first run: the rework stays the ladder's (`attempts` is
  # not touched).
  @doc false
  @spec visual_foundation?(Task.t()) :: boolean()
  def visual_foundation?(%Task{} = task) do
    enabled = Keyword.get(Application.get_env(:factory, :visual_foundation, []), :enabled, true)

    enabled != false and design_file?(task.project) and foundation_matches?(task) and
      depends_on_something?(task) and foundation_of_project?(task)
  end

  defp design_file?(%{path: root}) when is_binary(root),
    do: File.regular?(Path.join(root, Paths.design()))

  defp design_file?(_project), do: false

  defp foundation_matches?(task),
    do: task |> Repo.preload(:areas) |> Map.get(:areas) |> Enum.any?(&foundation_path?(&1.path))

  defp depends_on_something?(task),
    do: Repo.exists?(from d in Dependency, where: d.task_id == ^task.id)

  # Among the project's earlier candidates (lower code, touching the foundation globs, with a
  # dependency): none is done (the foundation was already laid) and none is still open (that one
  # is the foundation). A cancelled one is gone: its replacements take its place. The root, with
  # no dependency, is never among them, done or not.
  defp foundation_of_project?(task) do
    mine = code_key(task.code)

    earlier =
      Repo.all(
        from t in Task,
          join: a in assoc(t, :areas),
          join: d in Dependency,
          on: d.task_id == t.id,
          where: t.project_id == ^task.project_id and t.id != ^task.id,
          distinct: true,
          select: {t.code, t.status, a.path}
      )
      |> Enum.filter(fn {code, _status, path} ->
        code_key(code) < mine and foundation_path?(path)
      end)
      |> Enum.map(fn {_code, status, _path} -> status end)

    :done not in earlier and Enum.all?(earlier, &(&1 in [:done, :cancelled]))
  end

  defp foundation_path?(path) do
    globs = Application.get_env(:factory, :visual_foundation_globs, @default_foundation_globs)
    Enum.any?(globs, &Regex.match?(glob_regex(&1), path))
  end

  # `**/` is zero or more folders, a trailing `**` anything below, `*` anything inside one name.
  # In any case: `Theme.kt` and `Colors.cs` are the theme of their stacks (FAB-707.37).
  defp glob_regex(glob) do
    body =
      glob
      |> Regex.escape()
      |> String.replace("\\*\\*/", "(?:.*/)?")
      |> String.replace("\\*\\*", ".*")
      |> String.replace("\\*", "[^/]*")

    Regex.compile!("\\A#{body}\\z", "i")
  end

  # The order of task codes: the number, then the suffix of a replan's substitutes, so
  # `T-005 < T-005a < T-005b < T-006 < T-010 < T-010a`. A code without digits sorts first.
  @doc false
  @spec code_key(String.t() | nil) :: {non_neg_integer(), String.t()}
  def code_key(code) do
    case Regex.run(~r/(\d+)([[:alpha:]]*)/u, code || "") do
      [_, digits, suffix] -> {String.to_integer(digits), String.downcase(suffix)}
      nil -> {0, ""}
    end
  end

  defp rework_plan(task, decision, finished, opts) do
    gate_cycle = last_gate_cycle(task)

    policy =
      Diagnosis.diagnose(last_failure(task, gate_cycle), Keyword.put([], :attempts, finished))

    resolution = resolve_specialist(task, decision)
    model = model_for(:builder, decision.model)
    planned = Dispatch.plan_entries(task, role: :builder)
    grant = granted_report(task, finished)

    message_for =
      counted(
        fn t ->
          {initial, doctrine} = Session.initial_message(t, :builder, model, planned)

          text =
            [Policy.for_dispatch(policy), rejection_block(gate_cycle), grant, initial]
            |> Enum.reject(&is_nil/1)
            |> Enum.join("\n\n")

          {text, doctrine}
        end,
        opts
      )

    with_message(
      %{
        model: model,
        max_turns: policy.turns,
        message_for: message_for,
        entries: planned,
        note:
          [
            "Ladder: #{decision.step} (#{decision.reason}).",
            describe(resolution),
            first_line(grant)
          ]
          |> Enum.reject(&is_nil/1)
          |> Enum.join(" ")
      },
      task,
      opts
    )
  end

  # The `ladder` cycle `areas_granted` recorded on the cycle that just finished (FAB-405.9), or
  # `nil`: its grant line plus the blocker's own description of the change, which the message
  # needs because a blocker a grant answered is spent (`declared_blocker/1`) and the diagnosis no
  # longer repeats it. The cycle note keeps only the line.
  defp granted_report(task, finished) do
    number = max(finished, 1)

    report =
      Repo.one(
        from c in Cycle,
          where:
            c.task_id == ^task.id and c.role == "ladder" and c.outcome == @granted and
              c.number == ^number,
          limit: 1,
          select: c.report
      )

    if is_binary(report), do: report
  end

  defp first_line(nil), do: nil
  defp first_line(text), do: text |> String.split("\n", parts: 2) |> hd()

  @doc """
  The one line that names an area grant (FAB-405.9): it opens the `ladder` cycle that records
  the grant, and the rework that follows carries it in its message and in its cycle report.
  """
  @spec grant_line([String.t()]) :: String.t()
  def grant_line(files) do
    "Areas granted for the scope blocker you declared: #{Enum.join(files, ", ")}. Make in " <>
      "them the change the blocker described, and nothing beyond it."
  end

  @doc "The outcome of the `ladder` cycle that records an area grant."
  @spec granted_outcome() :: String.t()
  def granted_outcome, do: @granted

  defp rejection_block(nil), do: nil

  defp rejection_block(cycle),
    do: Rejection.block(gate_of(cycle), cycle.number, cycle.report)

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
      from d in DispatchRow,
        join: c in Cycle,
        on: c.id == d.cycle_id,
        where: c.task_id == ^task_id and d.inserted_at >= ^since,
        select: count(d.id)
    )
  end

  # Seconds until the OLDEST dispatch inside the round window leaves it (floor
  # `@round_wait_floor_seconds`, also used when none is recorded: the count came from `opts`).
  @doc false
  def round_frees_in(%Task{id: task_id}) do
    window = @round_window_hours * 3600
    since = DateTime.add(DateTime.utc_now(), -window, :second)

    oldest =
      Repo.one(
        from d in DispatchRow,
          join: c in Cycle,
          on: c.id == d.cycle_id,
          where: c.task_id == ^task_id and d.inserted_at >= ^since,
          select: min(d.inserted_at)
      )

    case oldest do
      nil ->
        @round_wait_floor_seconds

      at ->
        at
        |> DateTime.add(window, :second)
        |> DateTime.diff(DateTime.utc_now(), :second)
        |> max(@round_wait_floor_seconds)
    end
  end

  @doc """
  The concrete model id the ladder tier (`:base | :reinforced`) maps to for `role` on `track`.

  On the `:generic` track a role's `generic:` entry wins over the tier; without one (or on the
  `:software` track) the tier decides, and a missing tier falls back to `base`. A role map
  configured by hand replaces the default one whole, so a hand-set `verifier.base` with no
  `generic:` holds on both tracks.
  """
  @spec model_for(atom(), :base | :reinforced, Tracks.t()) :: String.t()
  def model_for(role, tier, track \\ :software) do
    models = Application.get_env(:factory, :models, @default_models)
    by_role = Map.get(models, role) || Map.fetch!(@default_models, role)
    track_model(by_role, track) || Map.get(by_role, tier) || Map.fetch!(by_role, :base)
  end

  defp track_model(by_role, :generic), do: Map.get(by_role, :generic)
  defp track_model(_by_role, _track), do: nil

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

  # The cycle that sent the task back last: a verifier or reviewer that did not approve, or a
  # builder whose commit was refused (changes outside the areas). An approval is not a
  # rejection, and any other builder cycle is not a gate.
  defp last_gate_cycle(task) do
    Repo.one(
      from c in Cycle,
        where:
          c.task_id == ^task.id and
            ((c.role in ["verifier", "reviewer"] and c.outcome != "approved") or
               (c.role == "builder" and c.outcome == "commit_refused")),
        order_by: [desc: c.id],
        limit: 1
    )
  end

  defp gate_of(%Cycle{role: "verifier"}), do: :verifier
  defp gate_of(%Cycle{role: "reviewer"}), do: :reviewer
  defp gate_of(%Cycle{role: "builder"}), do: :commit

  # The failure of the last gate, read from its recorded report: the findings and conformance
  # the reviewer wrote, the criteria the verifier's command pass failed, and the blocker the
  # builder declared in its own last cycle.
  defp last_failure(task, cycle) do
    report = if cycle, do: cycle.report || "", else: ""

    %{
      findings: Reviewer.parse_findings(report),
      conformance: Reviewer.parse_conformance(report),
      failed_criteria: failed_criteria(cycle, report),
      blocker: blocker_text(declared_blocker(task)),
      goal: task.goal || task.title
    }
  end

  defp failed_criteria(%Cycle{role: "verifier"}, report) do
    report |> Criteria.failed_from_report() |> Enum.map(&"#{&1.text} (`#{&1.command}`)")
  end

  defp failed_criteria(_cycle, _report), do: []

  # `## blocker` is the section `ReportResult` writes into the builder's cycle report.
  @blocker_section ~r/^## blocker\n(.*?)(?:\n\n## |\n\n---|\z)/ms

  # The first line of the blocker may say its kind (`kind: environment` / `kind: scope`).
  @kind_line ~r/\A\s*kind:\s*`?(environment|scope)`?\s*(?:\n|\z)/i

  # The structured line that may follow `kind: scope` (FAB-405.9): the files outside the areas the
  # fix needs. Paths are read from this line only, never from the free text.
  @files_line ~r/\A[ \t]*files:[ \t]*([^\n]*)/i

  # Read here for the next builder's diagnosis, by `Judge.if_approved/3`, which stops a refused
  # cycle with a blocker instead of sending it back to the builder (FAB-405.5), and by `Settle`,
  # which may answer one of `:scope` with an area grant (FAB-405.9). Returns `{kind, text, files}`
  # (`text` without the `kind:` line; `files` from the `files:` line right after `kind: scope`,
  # `[]` otherwise) or `nil`. A blocker of the `:environment` is the machine's (it blocks,
  # straight); one of `:scope` goes to the planner, or to an area grant. Without the `kind:` line,
  # the text decides: what `Criteria.FailureClass` reads as the environment is; the rest is scope.
  # A blocker an area grant already answered (a `ladder` cycle `areas_granted` after it) is spent.
  @doc false
  @spec declared_blocker(Task.t()) :: {:environment | :scope, String.t(), [String.t()]} | nil
  def declared_blocker(task) do
    cycle =
      Repo.one(
        from c in Cycle,
          where: c.task_id == ^task.id and c.role == "builder",
          order_by: [desc: c.id],
          limit: 1,
          select: %{id: c.id, report: c.report}
      )

    with %{id: id, report: report} when is_binary(report) <- cycle,
         [_whole, text] <- Regex.run(@blocker_section, report),
         trimmed when trimmed != "" <- String.trim(text),
         false <- granted_after?(task, id) do
      typed_blocker(trimmed, project_root(task))
    else
      _no_blocker -> nil
    end
  end

  defp granted_after?(task, cycle_id) do
    Repo.exists?(
      from c in Cycle,
        where:
          c.task_id == ^task.id and c.role == "ladder" and c.outcome == @granted and
            c.id > ^cycle_id
    )
  end

  @doc false
  @spec blocker_text({atom(), String.t(), [String.t()]} | nil) :: String.t() | nil
  def blocker_text({_kind, text, _files}), do: text
  def blocker_text(nil), do: nil

  defp typed_blocker(text, root) do
    case Regex.run(@kind_line, text) do
      [line, kind] ->
        rest = text |> String.replace_prefix(line, "") |> String.trim()
        kind = String.to_existing_atom(String.downcase(kind))
        {kind, if(rest == "", do: text, else: rest), files_of(kind, rest)}

      nil ->
        {text_kind(text, root), text, []}
    end
  end

  defp files_of(:scope, rest) do
    case Regex.run(@files_line, rest) do
      [_line, list] ->
        list
        |> String.split(",")
        |> Enum.map(&(&1 |> String.trim() |> String.trim("`") |> String.trim()))
        |> Enum.reject(&(&1 == ""))

      nil ->
        []
    end
  end

  defp files_of(_kind, _rest), do: []

  defp text_kind(text, root) do
    context = %{
      argv: [],
      output: text,
      code: 1,
      timed_out: false,
      declares_tool: &FailureClass.manifest_declares?(Criteria.tree_manifest(root), &1)
    }

    if FailureClass.classify(context) == :environment, do: :environment, else: :scope
  end

  defp project_root(%{project: %{path: path}}) when is_binary(path), do: path
  defp project_root(_task), do: nil
end
