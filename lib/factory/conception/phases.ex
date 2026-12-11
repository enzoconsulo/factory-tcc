defmodule Factory.Conception.Phases do
  @moduledoc """
  The roadmap comes alive (FAB-407.5): the conception wrote `roadmap.json`, and this module is
  the ACTUATOR that turns it into tasks, one phase at a time.

  ## What fires what

    * `Factory.Conception.approve/2` -> `enqueue_first/2`: the planner of phase 1 runs right
      after the human approval.
    * a task reaching `done` -> `maybe_enqueue/2` (called by `Factory.Queue.Worker` next to the
      security audit): when that closes a phase (`Factory.Security.Audit.closed_phases/1`, the
      SAME sensor), a job unique per `{project_id, phase_id}` is enqueued.
    * that job (`Factory.Conception.Phases.Worker`) calls `close_phase/3`: it runs the milestone
      of the roadmap entry (`milestone.command`, through `Factory.Criteria`); an approved
      milestone marks the phase done and plans the NEXT phase of the roadmap, once; a failed one
      only counts a failure and plans nothing.

  ## The planner of a phase

  `plan_phase/3` calls `Factory.Planner.plan/3` with a request made of the roadmap entry, the
  approval (`APPROVAL.md`, the chosen tile), the sketched screens of the phase
  (`Factory.Conception.Screens`), the project map (`MAP.md`), the decisions, the
  promoted lessons and what changed since the conception (finished tasks and phases). The model
  comes from `config :factory, :phase_planner` (`first:` for the first phase, `rest:` for the
  others). It asks the plan to declare ONE `phases` entry whose `version` is the roadmap id, so
  `Factory.Security.Audit` and this module read the same phase.

  ## The living roadmap

  A phase with 2 replanned tasks or 2 failed milestones enqueues `reassess/4` (a job that waits
  for the quota, FAB-407.15): a critic (model
  `config :factory, :phase_planner, critic:`) rewrites ONLY the phases not yet planned
  (completed and in-progress phases are copied verbatim, then the whole roadmap is validated
  again by `Factory.Conception.Roadmap`). If the critic says the scope changed, the human is
  called: `scope_review` is set to `"pending"`, an event is emitted and nothing is planned until
  `confirm_scope/1`.

  ## The quality gates (FAB-705.3)

  The roadmap command runs first, with the app down, as the suite of every task does (R-Z50); a
  command that runs a `gate:*` stage is the exception and runs inside the server. After it passed,
  the milestone goes on inside `Factory.Milestone.Server.with_server/3`: the app the project
  declares in the `serve` stage of `_management/ci.json` is up while the rest runs and down after
  it (no `serve` stage, nothing starts). When the roadmap command passed and the phase has
  `"interface": true`, the six quality gates generated from the roadmap's `quality`
  (`Factory.Milestone.Gates`) run too, through `Factory.Criteria`, after the factory writes
  `_management/conception/quality-gates.json` for the project's scripts. Every failed or missing
  gate is a failure of the SAME milestone: the failure counts once and each gate gets its own
  corrective task.

  ## The milestone review (FAB-705.3)

  Only after that whole mechanical pass approved an interface phase (and while the app is still
  up), its screens are captured at every page and width of `quality` (`Capture.png/3`, height
  900) into `_management/conception/milestones/<phase>/screens/`; with the app down, ONE paid
  reviewer (`Factory.Milestone.Review`) judges them against the rubric and the chosen tile.
  Anchored findings fail the milestone like a gate, with at most two correctives (one `visual`,
  one `architecture`, a `:judged` criterion per finding); no server, no browser, a failed
  capture, an unreadable answer or a provider error leave it inconclusive. With the app still up,
  the interface gate checks the same pages and widths (`Review.page_gate/4`, FAB-705.5): a
  blocking finding fails the milestone with one `interface` corrective and no paid call.

  Where the screen opens in no browser (`quality.screens` `"stage"`, FAB-705.7), the project's
  `gate:screens` writes one file per screen name into that same folder: a `<name>.png` goes to
  the reviewer as it is, a `<name>.txt` is rendered by `Factory.Milestone.TerminalScreen` and
  `Capture.png/3` in the terminal frame, a `<name>.svg` (the toolkit's own export) is opened by
  `Capture.png/3` in the frame of the roadmap's surface. No server and no page gate are needed
  there.

  ## The end

  The milestone of the LAST phase of a software roadmap also checks the delivery package
  (FAB-407.6, `Factory.Delivery.check/1`: DEPLOY.md, `.env.example`, CI, CHECKLIST.md and the
  README's `## Maintenance`); the planner of that phase is asked for it. An incomplete package is
  a failed milestone (`"gate" => "delivery"` in the state), with its corrective task. When the
  last phase is closed with an approved milestone and package no planner runs: the project gets
  `conception_state: "delivery_ready"`, `delivery: "ready"` in the state file and the
  `[:factory, :roadmap, :delivery_ready]` event.

  State lives in `<project>/_management/conception/roadmap-state.json`.
  """

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Factory.Conception
  alias Factory.Conception.Capture
  alias Factory.Conception.Phases.Worker
  alias Factory.Conception.Roadmap
  alias Factory.Conception.Screens
  alias Factory.Conception.Surface
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.Criteria
  alias Factory.Criteria.Suite
  alias Factory.Delivery
  alias Factory.Events
  alias Factory.JsonAnswer
  alias Factory.Management.Json
  alias Factory.Management.Paths
  alias Factory.Milestone.Gates
  alias Factory.Milestone.Review
  alias Factory.Milestone.Server
  alias Factory.Milestone.TerminalScreen
  alias Factory.Planner
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Projects.PlanningRun
  alias Factory.Projects.Project
  alias Factory.Provider
  alias Factory.Provider.Block
  alias Factory.Provider.Request
  alias Factory.Queue.Workspace
  alias Factory.RawFile
  alias Factory.Repo
  alias Factory.Security.Audit
  alias Factory.SimulatedUsers
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Team.Lesson
  alias Factory.Tracks

  @state_file "roadmap-state.json"
  @defaults %{
    first: "opus-5",
    rest: "sonnet-5",
    critic: "opus-5",
    replan_limit: 2,
    milestone_failure_limit: 2
  }

  @doc "The effective configuration (`config :factory, :phase_planner` over the defaults)."
  @spec config() :: map()
  def config do
    Map.merge(@defaults, Map.new(Application.get_env(:factory, :phase_planner, %{})))
  end

  @doc "The planner model of a phase: `first:` for the first roadmap phase, `rest:` for the others."
  @spec model_for(map(), String.t()) :: String.t()
  def model_for(%{"phases" => phases}, phase_id) do
    case phases do
      [%{"id" => ^phase_id} | _] -> config().first
      _ -> config().rest
    end
  end

  # --- files ----------------------------------------------------------------------------

  @doc "`{:ok, roadmap}` read from `roadmap.json`, or `{:error, :no_roadmap}`."
  @spec roadmap(Project.t()) :: {:ok, map()} | {:error, term()}
  def roadmap(%Project{} = project) do
    with {:ok, text} <- :file.read_file(file(project, "roadmap.json"), [:raw]),
         {:ok, %{"phases" => [_ | _]} = map} <- Jason.decode(text) do
      {:ok, map}
    else
      _ -> {:error, :no_roadmap}
    end
  end

  @interface_fix "fix: interface gate"

  @doc """
  Whether `task` is the corrective of a milestone the interface gate failed (FAB-705.6): a
  milestone row of its project, titled `fix: interface gate`, cites it (`fix/3`). Read by that
  structure, never by the task's title. `{:corrective, quality}` with the roadmap's `quality`
  (`nil` when the roadmap has none, or there is no roadmap); `:none` otherwise.
  """
  @spec interface_corrective(Task.t()) :: {:corrective, map() | nil} | :none
  def interface_corrective(%Task{} = task) do
    if citing_phase(task, @interface_fix),
      do: {:corrective, quality(task.project)},
      else: :none
  end

  # The title `fix/3` gives the corrective of the `screens` gate (`"fix: gate " <> gate`).
  @screens_fix "fix: gate screens"

  @doc """
  Whether `task` is the corrective of a milestone whose `gate:screens` failed (FAB-705.7): a
  milestone row titled `fix: gate screens` cites it. `{:corrective, roadmap, entry}` with the
  roadmap and the phase's entry, for `Factory.Milestone.Gates.missing_screens/3`; `:none`
  otherwise (also with no `stage` roadmap or no such phase in it).
  """
  @spec screens_corrective(Task.t()) :: {:corrective, map(), map()} | :none
  def screens_corrective(%Task{} = task) do
    with version when is_binary(version) <- citing_phase(task, @screens_fix),
         {:ok, %{"quality" => %{} = quality} = roadmap} <- roadmap(task.project),
         true <- Gates.stage?(quality),
         %{} = entry <- Enum.find(roadmap["phases"], &(&1["id"] == version)) do
      {:corrective, roadmap, entry}
    else
      _ -> :none
    end
  end

  @doc """
  Whether a corrective row of the task's project's milestones cites it (`fix/3`: a corrective born
  of a failed milestone, whatever the gate). The plan's rows also cite tasks but are not marked
  (R-Z49). Read by that structure, never by the title (R-Z43).
  """
  @spec milestone_corrective?(Task.t()) :: boolean()
  def milestone_corrective?(%Task{} = task) do
    Repo.exists?(
      from(m in Milestone,
        join: p in Phase,
        on: p.id == m.phase_id,
        where: p.project_id == ^task.project_id and m.task_code == ^task.code and m.corrective
      )
    )
  end

  # The version of the phase whose milestone row titled `title` cites `task`, or nil.
  defp citing_phase(task, title) do
    Repo.one(
      from(m in Milestone,
        join: p in Phase,
        on: p.id == m.phase_id,
        where:
          p.project_id == ^task.project_id and m.task_code == ^task.code and m.title == ^title,
        select: p.version,
        limit: 1
      )
    )
  end

  defp quality(project) do
    case roadmap(project) do
      {:ok, %{"quality" => %{} = quality}} -> quality
      _none -> nil
    end
  end

  @doc "The state of the roadmap (`%{\"phases\" => %{}}` when nothing happened yet)."
  @spec state(Project.t()) :: map()
  def state(%Project{} = project) do
    with {:ok, text} <- :file.read_file(file(project, @state_file), [:raw]),
         {:ok, %{} = map} <- Jason.decode(text) do
      Map.put_new(map, "phases", %{})
    else
      _ -> %{"phases" => %{}}
    end
  end

  # Raw (FAB-503.5): the state is read and saved on every move of the roadmap, and would queue
  # each time on `file_server_2`.
  defp save_state(project, state) do
    RawFile.mkdir_p!(Conception.directory(project))
    File.write!(file(project, @state_file), Json.encode!(state), [:raw])
    _ = Conception.commit_artifacts(project, "roadmap state")
    state
  end

  defp update_phase(project, phase_id, fun) do
    state = state(project)
    entry = fun.(Map.get(state["phases"], phase_id, %{}))
    save_state(project, put_in(state, ["phases", phase_id], entry))
  end

  defp file(project, name), do: project |> Conception.directory() |> Path.join(name)

  # --- triggers -------------------------------------------------------------------------

  @doc """
  After the approval: enqueues the planner of the first phase of the roadmap. `{:ok, jobs}`
  (0 when the job already existed or there is no roadmap).
  """
  @spec enqueue_first(Project.t(), keyword()) :: {:ok, non_neg_integer()}
  def enqueue_first(%Project{} = project, opts \\ []) do
    case roadmap(project) do
      {:ok, %{"phases" => [%{"id" => id} | _]}} -> insert(Worker.plan_job(project.id, id), opts)
      _ -> {:ok, 0}
    end
  end

  @doc """
  After a task is `done`: enqueues the closing of every roadmap phase that completion has just
  closed. Only phases whose `version` is an id of the roadmap count.
  """
  @spec maybe_enqueue(Task.t(), keyword()) :: {:ok, non_neg_integer()}
  def maybe_enqueue(%Task{project_id: project_id} = task, opts \\ []) do
    with %Project{conception_state: "approved"} = project <- Repo.get(Project, project_id),
         {:ok, roadmap} <- roadmap(project) do
      ids = Enum.map(roadmap["phases"], & &1["id"])

      jobs =
        task
        |> Audit.closed_phases()
        |> Enum.filter(&(&1.version in ids))
        |> Enum.map(&insert(Worker.close_job(&1, attempt(project, &1.version)), opts))

      {:ok, jobs |> Enum.map(&elem(&1, 1)) |> Enum.sum()}
    else
      _ -> {:ok, 0}
    end
  end

  @in_motion ~w(available scheduled executing retryable)

  @doc """
  Is the phase conveyor of the project moving? True while a job of `Phases.Worker` (plan, close
  or reassess) for the project is `available`, `scheduled`, `executing` or `retryable`. The
  autopilot reads it as pending work: between the last task of a phase and the first of the next
  nothing is in a task state, yet work is about to exist. A refused plan or a discarded job ends
  the wait because the job leaves those states.
  """
  @spec in_motion?(integer()) :: boolean()
  def in_motion?(project_id) do
    from(j in Oban.Job,
      where:
        j.worker == ^worker_name() and j.state in ^@in_motion and
          fragment("?->>'project_id' = ?", j.args, ^to_string(project_id))
    )
    |> Repo.exists?()
  end

  @doc """
  The reconciler of the closing trigger: enqueues the closing of every roadmap phase of the
  project whose tasks are all finished and whose CURRENT attempt (the failed milestones so far)
  has no closing job yet. `maybe_enqueue/2` only runs at a `done`; if it did not enqueue once,
  nothing else would, and after a failed milestone the corrective's `done` is the only trigger.

  A job `available`, `scheduled`, `executing`, `retryable`, `completed` or `cancelled` covers
  its `{phase, attempt}` (a cancelled one was refused for good: reopening it would be a paid
  loop). A `discarded` one died (Oban gave up), and is reopened at most `@max_reopenings`
  times. A phase at its milestone failure limit (`milestone_failure_limit` plus the allowance
  the operator granted, FAB-407.26) is not closed again (FAB-407.15): it waits for
  `retry_phase/3` (`mix factory.roadmap --retry`). Idempotent (the job is unique per `{project_id, phase_id, attempt}`).
  `{:ok, enqueued}`.
  """
  @spec reconcile_closing(integer(), keyword()) :: {:ok, non_neg_integer()}
  def reconcile_closing(project_id, opts \\ []) do
    with %Project{conception_state: "approved"} = project <- Repo.get(Project, project_id),
         {:ok, roadmap} <- roadmap(project) do
      ids = Enum.map(roadmap["phases"], & &1["id"])
      closings = closing_states(project_id)
      phases = state(project)["phases"]

      jobs =
        from(p in Phase, where: p.project_id == ^project_id and p.version in ^ids, order_by: p.id)
        |> Repo.all()
        |> Enum.filter(&Audit.phase_done?/1)
        |> Enum.map(&{&1, attempt(project, &1.version)})
        |> Enum.filter(fn {phase, attempt} ->
          attempt < milestone_limit(phases[phase.version]) and reopen?(closings, phase, attempt)
        end)
        |> Enum.map(fn {phase, attempt} -> insert(Worker.close_job(phase, attempt), opts) end)

      {:ok, jobs |> Enum.map(&elem(&1, 1)) |> Enum.sum()}
    else
      _ -> {:ok, 0}
    end
  end

  @max_reopenings 2

  # The milestone failure limit of a phase: the config plus what the operator granted with
  # `retry_phase/3` (FAB-407.26; absent = 0).
  defp milestone_limit(entry),
    do: config().milestone_failure_limit + Map.get(entry || %{}, "milestone_allowance", 0)

  @doc """
  The operator's door of a phase at its milestone failure limit (FAB-407.26): grants one more
  budget of `milestone_failure_limit` failures (`"milestone_allowance"` becomes the failures so
  far: the next milestone can make correctives again) and enqueues the closing of the current
  attempt (`reconcile_closing/2`). `milestone_failures` is not reset: it is the identity of the
  closing job. A phase not in the state, `done` or below its limit is refused with nothing
  written and no job. `{:ok, enqueued}` (1 when the phase is all done).
  """
  @spec retry_phase(Project.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, :unknown_phase | :phase_done | :not_at_limit}
  def retry_phase(%Project{} = project, phase_id, opts \\ []) do
    case state(project)["phases"][phase_id] do
      nil ->
        {:error, :unknown_phase}

      %{"status" => "done"} ->
        {:error, :phase_done}

      entry ->
        failures = Map.get(entry, "milestone_failures", 0)

        if failures < milestone_limit(entry) do
          {:error, :not_at_limit}
        else
          _ = update_phase(project, phase_id, &Map.put(&1, "milestone_allowance", failures))
          reconcile_closing(project.id, opts)
        end
    end
  end

  # Not covered by a live, finished or refused job, and not dead too many times already.
  defp reopen?(closings, %Phase{id: id}, attempt) do
    states = Map.get(closings, {to_string(id), attempt}, [])

    not Enum.any?(states, &(&1 != "discarded")) and
      Enum.count(states, &(&1 == "discarded")) <= @max_reopenings
  end

  # `{phase_id, attempt} => [state]` of every closing job of the project.
  defp closing_states(project_id) do
    from(j in Oban.Job,
      where:
        j.worker == ^worker_name() and
          fragment("?->>'project_id' = ?", j.args, ^to_string(project_id)) and
          fragment("?->>'phase_id' IS NOT NULL", j.args),
      select:
        {fragment("?->>'phase_id'", j.args),
         fragment("COALESCE((?->>'attempt')::int, 0)", j.args), j.state}
    )
    |> Repo.all()
    |> Enum.group_by(fn {phase, attempt, _state} -> {phase, attempt} end, &elem(&1, 2))
  end

  @detail_length 200

  @doc """
  Why the phase conveyor of the project stopped, in one line, or `nil`: when the conception is
  approved and the MOST RECENT job of `Phases.Worker` for the project is `cancelled` or
  `discarded`, its kind (plan, close, reassess), its target, its state and the end of its last
  error. Without a dead job, a phase not done at its milestone failure limit (FAB-407.15): it
  waits for a human decision, and the line names the door (`mix factory.roadmap --retry`,
  FAB-407.26). The autopilot puts it in `stop_detail` when it stops with
  `:no_ready_task`, so a refused plan or a failed phase does not read as "the work is over".
  """
  @spec stop_detail(integer()) :: String.t() | nil
  def stop_detail(project_id) do
    case Repo.get(Project, project_id) do
      %Project{conception_state: "approved"} = project ->
        dead_job(latest_job(project_id)) || at_limit(project)

      _ ->
        nil
    end
  end

  defp dead_job(%Oban.Job{state: state} = job) when state in ["cancelled", "discarded"] do
    line = "phase #{job_kind(job.args)} job #{state}"

    case job.errors |> List.last() |> error_text() |> one_line() do
      "" -> line
      error -> line <> ": " <> last(error, @detail_length - String.length(line) - 2)
    end
  end

  defp dead_job(_job), do: nil

  defp at_limit(project) do
    Enum.find_value(state(project)["phases"], fn {id, entry} ->
      failures = Map.get(entry, "milestone_failures", 0)

      if entry["status"] != "done" and failures >= milestone_limit(entry) do
        # Cut from the front: the command at the end is the part the operator copies.
        last(
          "phase #{id}: #{failures} failed milestones, waits for a human decision " <>
            "(to run it again: mix factory.roadmap --project #{project.name} --retry #{id})",
          @detail_length
        )
      end
    end)
  end

  defp last(text, keep) when keep <= 0, do: String.slice(text, 0, 0)

  defp last(text, keep) do
    size = String.length(text)
    if size > keep, do: String.slice(text, size - keep, keep), else: text
  end

  defp latest_job(project_id) do
    from(j in Oban.Job,
      where:
        j.worker == ^worker_name() and
          fragment("?->>'project_id' = ?", j.args, ^to_string(project_id)),
      order_by: [desc: j.id],
      limit: 1
    )
    |> Repo.one()
  end

  defp job_kind(%{"plan" => id}), do: "plan (#{id})"
  defp job_kind(%{"reassess" => id}), do: "reassess (#{id})"

  defp job_kind(%{"phase_id" => id} = args),
    do: "close (phase #{id}, attempt #{args["attempt"] || 0})"

  defp job_kind(_args), do: "unknown"

  defp error_text(%{"error" => text}) when is_binary(text), do: text
  defp error_text(%{error: text}) when is_binary(text), do: text
  defp error_text(_none), do: ""

  defp one_line(text), do: text |> String.split() |> Enum.join(" ")

  defp worker_name, do: inspect(Worker)

  @doc """
  After a replan: when a phase reached the replan limit and was not yet reassessed, enqueues
  the reassessment job (unique per project and phase).
  """
  @spec maybe_enqueue_reassess(integer(), keyword()) :: {:ok, non_neg_integer()}
  def maybe_enqueue_reassess(project_id, opts \\ []) do
    with %Project{conception_state: "approved"} = project <- Repo.get(Project, project_id),
         {id, _entry} <- Enum.find(state(project)["phases"], &needs_reassess?(project, &1)) do
      insert(Worker.reassess_job(project_id, id), opts)
    else
      _ -> {:ok, 0}
    end
  end

  # How many milestones of the phase already failed: part of the closing job's identity, so a
  # failed milestone does not make the next closing "already enqueued" forever.
  defp attempt(project, phase_id),
    do: get_in(state(project), ["phases", phase_id, "milestone_failures"]) || 0

  defp needs_reassess?(project, {_id, %{"status" => "planned"} = entry}) do
    not Map.get(entry, "reassessed", false) and replans(project, entry) >= config().replan_limit
  end

  defp needs_reassess?(_project, _other), do: false

  defp insert(changeset, opts) do
    case Oban.insert(Keyword.get(opts, :oban, Oban), changeset) do
      {:ok, %Oban.Job{conflict?: false}} -> {:ok, 1}
      _ -> {:ok, 0}
    end
  end

  # --- planning a phase -----------------------------------------------------------------

  @doc """
  Plans ONE phase of the roadmap. Refused, writing nothing, when the phase is not in the
  roadmap, was already planned (`{:error, :already_planned}`), a dependency is not done
  (`{:error, {:dependency_not_done, id}}`) or a scope review is pending.

  Options: `:needle` (the fake provider), `:model` (overrides the configured one).
  Returns `{:ok, %{phase: id, model: model, tasks: [task]}}`.
  """
  @spec plan_phase(Project.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan_phase(%Project{} = project, phase_id, opts \\ []) do
    project = Repo.get!(Project, project.id)
    state = state(project)

    with {:ok, roadmap} <- roadmap(project),
         {:ok, entry} <- find_phase(roadmap, phase_id),
         :ok <- not_planned(state, phase_id),
         :ok <- no_scope_review(state),
         :ok <- dependencies_done(state, entry) do
      model = Keyword.get(opts, :model) || model_for(roadmap, phase_id)
      usage? = SimulatedUsers.required_in_plan?(roadmap, entry)

      plan_opts =
        Keyword.merge(Keyword.take(opts, [:needle, :root]),
          model: model,
          require_phase: phase_id,
          stack_request: read(project, "request.md") || "",
          usage_tasks: usage?,
          interface: entry["interface"] == true,
          surface: Roadmap.surface(roadmap),
          screens: project |> Screens.of_phase(phase_id) |> Enum.map(& &1.id)
        )

      with {:ok, %{tasks: tasks} = planned} <-
             Planner.plan(request(project, roadmap, entry, state, usage?), project, plan_opts) do
        _ = install_driver(project, usage?, SimulatedUsers.driver(Roadmap.surface(roadmap)))
        record_planned(project, phase_id, model, tasks, planned)
        promote_ready(project)
        {:ok, %{phase: phase_id, model: model, tasks: tasks}}
      end
    end
  end

  @doc """
  Promotes to `:ready` the project's `:backlog` tasks whose dependencies are all `:done` (the
  same rule as `mix factory.plan`). Idempotent; returns how many were promoted. Without it a
  planned phase sits in backlog and the autopilot stops with `:no_ready_task`.
  """
  @spec promote_ready(Project.t()) :: non_neg_integer()
  def promote_ready(%Project{id: id}) do
    from(t in Task, where: t.project_id == ^id, preload: [:areas, :dependencies])
    |> Repo.all()
    |> Transition.promote_ready()
  end

  # The shape of the written graph (`Factory.Planner.Graph.shape/1`) and how many width issues
  # the planner left standing after its one revision.
  defp record_planned(project, phase_id, model, tasks, planned) do
    update_phase(project, phase_id, fn _ ->
      %{
        "status" => "planned",
        "model" => model,
        "tasks" => Enum.map(tasks, & &1.code),
        "milestone_failures" => 0,
        "shape" => shape_entry(planned[:shape]),
        "width_issues_left" => Map.get(planned, :width_left, 0)
      }
    end)
  end

  defp shape_entry(nil), do: nil

  defp shape_entry(shape),
    do: Map.new(shape, fn {key, value} -> {Atom.to_string(key), value} end)

  defp find_phase(%{"phases" => phases}, id) do
    case Enum.find(phases, &(&1["id"] == id)) do
      nil -> {:error, {:unknown_phase, id}}
      entry -> {:ok, entry}
    end
  end

  defp not_planned(state, id) do
    if Map.has_key?(state["phases"], id), do: {:error, :already_planned}, else: :ok
  end

  defp no_scope_review(%{"scope_review" => "pending"}), do: {:error, :scope_review_pending}
  defp no_scope_review(_state), do: :ok

  defp dependencies_done(state, entry) do
    case Enum.find(entry["depends_on"], &(get_in(state, ["phases", &1, "status"]) != "done")) do
      nil -> :ok
      id -> {:error, {:dependency_not_done, id}}
    end
  end

  defp request(project, roadmap, entry, state, usage?) do
    [
      "Plan phase #{entry["id"]} of the project roadmap. Plan ONLY this phase.",
      "<roadmap-phase>\n#{Jason.encode!(entry, pretty: true)}\n</roadmap-phase>",
      if(usage?, do: section("usage-tasks", usage_brief(roadmap, entry))),
      section("approval", read(project, "APPROVAL.md")),
      section("screens", project |> Screens.of_phase(entry["id"]) |> Screens.table()),
      section("map", read_management(project, Paths.map())),
      section("decisions", read_management(project, Paths.decisions())),
      section("lessons", lessons(project)),
      section("changes-since-conception", changes(project, state)),
      delivery_section(project, roadmap, entry),
      closing(entry, last_planned?(roadmap, entry, state))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  # R-Z53: the plan of the LAST phase (software) reads what the delivery gate will ask.
  defp delivery_section(project, roadmap, entry) do
    if Tracks.for_domain(project.domain) == :software and last_phase?(project, roadmap, entry),
      do: section("delivery-package", Enum.join(Delivery.requirements(project.path), "
"))
  end

  # The replay criteria of the usage task run the surface's driver from the project (FAB-705.4,
  # FAB-705.9).
  defp install_driver(project, true, driver), do: SimulatedUsers.install_driver(project, driver)
  defp install_driver(_project, false, _driver), do: nil

  # FAB-705.4: the usage task of an interface phase, each goal from the roadmap's flows.
  defp usage_brief(roadmap, entry),
    do:
      SimulatedUsers.planning_brief(
        entry["id"],
        get_in(roadmap, ["quality", "flows"]),
        SimulatedUsers.driver(Roadmap.surface(roadmap))
      )

  # The last phase to be planned: every other phase of the roadmap is already planned or done.
  defp last_planned?(roadmap, entry, state) do
    Enum.all?(
      roadmap["phases"],
      &(&1["id"] == entry["id"] or Map.has_key?(state["phases"], &1["id"]))
    )
  end

  defp closing(entry, last?) do
    version = ~s("version": "#{entry["id"]}")

    "In the JSON, declare ONE entry in `phases`: `#{version}`, title #{entry["title"]} and " <>
      "one milestone per task that proves a deliverable (`task` is the local id of that " <>
      "task). The phase milestone is: #{entry["milestone"]["criterion"]} " <>
      "(`#{entry["milestone"]["command"]}`). Keep every screen consistent with the approved " <>
      "visual direction." <> package_request(last?)
  end

  # The milestone of the last phase also checks the delivery package (`Factory.Delivery`).
  defp package_request(false), do: ""

  defp package_request(true) do
    " This is the LAST phase of the roadmap: plan the tasks of the delivery package too - " <>
      "DEPLOY.md step by step, .env.example declaring every environment variable the code " <>
      "reads, a CI (.github/workflows/ci.yml), a one-page CHECKLIST.md with what only the " <>
      "human does (accounts, keys, domain, store, privacy law) and a `## Maintenance` " <>
      "section in README.md saying how to ask for a change and report a defect with " <>
      "`mix factory.plan`. The milestone checks this package before the project is delivered."
  end

  defp section(_tag, nil), do: nil
  defp section(_tag, ""), do: nil
  defp section(tag, text), do: "<#{tag}>\n#{String.trim(text)}\n</#{tag}>"

  defp read(project, name) do
    case File.read(file(project, name)) do
      {:ok, text} -> text
      _ -> nil
    end
  end

  defp read_management(project, relative) do
    case File.read(Path.join(project.path, relative)) do
      {:ok, text} -> text
      _ -> nil
    end
  end

  defp lessons(project) do
    texts =
      Repo.all(
        from(l in Lesson,
          where: l.project_id == ^project.id and l.state == :promoted,
          order_by: l.id,
          select: l.text
        )
      )

    if texts == [], do: nil, else: Enum.map_join(texts, "\n", &"- #{&1}")
  end

  defp changes(project, state) do
    done =
      Repo.all(
        from(t in Task,
          where: t.project_id == ^project.id and t.status == :done,
          order_by: t.code,
          select: {t.code, t.title}
        )
      )

    phases = for {id, %{"status" => "done"}} <- state["phases"], do: id

    if done == [] do
      nil
    else
      header = "Phases completed: #{phases |> Enum.sort() |> Enum.join(", ")}"
      Enum.join([header | Enum.map(done, fn {code, title} -> "- #{code}: #{title}" end)], "\n")
    end
  end

  # --- closing a phase ------------------------------------------------------------------

  @doc """
  Closes a phase: the milestone runs; approved -> the phase is `done` and the next one is
  planned (or the project becomes `delivery_ready`); failed -> a failure is counted and, at the
  limit, the remaining roadmap is reassessed.

  Returns `{:ok, :planned, result}`, `{:ok, :delivery_ready}`, `{:ok, :milestone_failed}`,
  `{:ok, :waiting}` (closed again, the next phase is already planned), `{:ok, :already_closed}`
  or `{:error, reason}`. Option `:milestone` (a function `(project, entry) -> :passed | :failed`)
  replaces the roadmap command's run, for tests; the server and the quality gates still run.
  Before a milestone runs, the main tree takes the dependencies of its lockfiles
  (`Factory.Queue.Workspace.refresh_main/2`, `:worktree` only), with the options `:isolation`,
  `:worktree_base`, `:setup_runner` and `:share_deps` (by default the config, as for a task).
  """
  @spec close_phase(Project.t(), Phase.t(), keyword()) ::
          {:ok, atom()} | {:ok, atom(), map()} | {:error, term()}
  def close_phase(%Project{} = project, %Phase{version: id}, opts \\ []) do
    project = Repo.get!(Project, project.id)

    with {:ok, roadmap} <- roadmap(project),
         {:ok, entry} <- find_phase(roadmap, id) do
      case get_in(state(project), ["phases", id, "status"]) do
        "done" -> advance(project, roadmap, entry, opts)
        _ -> judge(project, roadmap, entry, opts)
      end
    end
  end

  # In `:worktree` the main tree, where the milestone runs, never had an install: it takes the
  # dependencies of its lockfiles first. What that returns never changes the verdict (an install
  # that failed leaves the command to say what is missing).
  defp judge(project, roadmap, entry, opts) do
    _ = Workspace.refresh_main(project, opts)

    case verdict(project, roadmap, entry, opts) do
      :passed ->
        update_phase(project, entry["id"], &Map.put(&1, "status", "done"))
        _ = SimulatedUsers.maybe_enqueue(project, roadmap, entry)
        advance(project, roadmap, entry, opts)

      {:failures, failures} ->
        failed(project, entry, failures, opts)

      inconclusive ->
        unproven(project, entry, inconclusive)
    end
  end

  @screen_widths [375, 768, 1280]
  @screen_height 900

  # The roadmap command runs FIRST, with the app down, as the suite and the unmarked criteria of
  # every task do (R-Z50): a test of the project that starts the app, or clears its build folder,
  # collides with the app of the `serve` stage if it runs inside it. A command that is red or
  # inconclusive is the verdict and the app never starts. An approved one goes on with the app the
  # project declares up (`Factory.Milestone.Server`; without a `serve` stage nothing starts): the
  # quality gates of an interface phase (`Factory.Milestone.Gates`), the usage script and, at the
  # end of the roadmap, the delivery package. The exception is a command that runs a `gate:*`
  # stage of the tree's `ci.json` (`Gates.runs_gate?/2`): it needs the app and runs inside the
  # server, as before. Any failure or missing gate fails the milestone with the LIST of failures;
  # otherwise an inconclusive gate leaves it inconclusive; otherwise it is approved. An app that
  # does not start fails it; a server that cannot be judged (busy port, refused declaration) is
  # inconclusive. Options `:probe_ms` and `:stop_wait_ms` go to the server, for tests. When all of
  # that approved an interface phase, its screens are captured with the app still up and the
  # milestone reviewer judges them after the app is down (`screens/5`, `review/4`).
  defp verdict(project, roadmap, entry, opts) do
    gate? = Gates.runs_gate?(entry["milestone"]["command"], Gates.gate_commands(project.path))
    first = if gate?, do: nil, else: milestone(project, entry, opts)

    cond do
      gate? -> serve(project, roadmap, entry, opts, fn -> milestone(project, entry, opts) end)
      first == :passed -> serve(project, roadmap, entry, opts, fn -> :passed end)
      true -> command_verdict(first)
    end
  end

  defp serve(project, roadmap, entry, opts, command) do
    run = fn server ->
      {:verdict, inside_server(project, roadmap, entry, server, command, opts)}
    end

    case Server.with_server(project.path, run, Keyword.take(opts, [:probe_ms, :stop_wait_ms])) do
      {:verdict, {:screens, screens, gate}} ->
        opts = Keyword.merge(opts, page_gate: gate, surface: Roadmap.surface(roadmap))
        review(project, entry, screens, opts)

      {:verdict, verdict} ->
        verdict

      {:failed, result} ->
        {:failures, [{:server, result}]}

      {:inconclusive, _result} = inconclusive ->
        inconclusive
    end
  end

  defp inside_server(project, roadmap, entry, server, command, opts) do
    case command.() do
      :passed -> after_command(project, roadmap, entry, server, opts)
      result -> command_verdict(result)
    end
  end

  defp command_verdict({:inconclusive, _result} = verdict), do: verdict
  defp command_verdict(:inconclusive), do: :inconclusive
  defp command_verdict(failure), do: {:failures, [failure]}

  defp after_command(project, roadmap, entry, server, opts) do
    {gate_failures, gate_unproven} = gates(project, roadmap, entry, server)
    {usage_failures, usage_unproven, window_shots} = usage_script(project, entry, server)
    unproven = gate_unproven ++ usage_unproven

    failures =
      case package(project, roadmap, entry, opts) do
        :ok -> gate_failures ++ usage_failures
        {:failed, problems} -> gate_failures ++ usage_failures ++ [{:delivery, problems}]
      end

    cond do
      failures != [] ->
        {:failures, failures ++ page_failures(project, roadmap, entry, server, opts)}

      unproven != [] ->
        {:inconclusive, hd(unproven)}

      true ->
        project |> screens(roadmap, entry, server, opts) |> with_window_shots(window_shots)
    end
  end

  # A milestone that already failed its mechanical pass still shows the page to the page gate
  # (FAB-705.5, no model, the app is up): a blocking finding adds the interface failure the review
  # would give, so one milestone carries every correction. A capture or gate that cannot measure
  # adds nothing; the review of the screens (paid) is not run.
  defp page_failures(
         project,
         %{"quality" => %{} = quality},
         %{"interface" => true} = entry,
         %{url: url},
         opts
       ) do
    with true <- Review.enabled?() and not Gates.stage?(quality),
         {:screens, shots, %{blocking: [_ | _] = blocking}} <-
           capture_screens(project, quality, entry, url, opts) do
      [{:review, "interface", blocking, shots}]
    else
      _ -> []
    end
  end

  defp page_failures(_project, _roadmap, _entry, _server, _opts), do: []

  # The real window's PNG (FAB-705.10) go to the review after the phase's own screens; with no
  # review of screens (no interface, no `quality`) they stay as evidence only.
  defp with_window_shots({:screens, shots, gate}, window), do: {:screens, shots ++ window, gate}
  defp with_window_shots(verdict, _window), do: verdict

  # The screens the milestone reviewer judges (`Factory.Milestone.Review`), captured ONLY after
  # the whole mechanical pass approved and while the app is still up: one per page and width of
  # the roadmap's `quality` (height 900 px), in
  # `_management/conception/milestones/<phase>/screens/<page>-<width>.png`. A phase with no
  # interface, a roadmap with no `quality` or a disabled review passes here; no server (no
  # `serve` stage), no browser or a failed capture leaves the milestone inconclusive. Option
  # `:capture` (`(target, png, opts) -> {:ok, png} | {:error, reason}`) replaces
  # `Capture.png/3`, for tests.
  defp screens(
         project,
         %{"quality" => %{} = quality} = roadmap,
         %{"interface" => true} = entry,
         server,
         opts
       ) do
    cond do
      not Review.enabled?() -> :passed
      Gates.stage?(quality) -> stage_screens(project, roadmap, entry, opts)
      server == nil -> {:review_inconclusive, :no_server}
      true -> capture_screens(project, quality, entry, server.url, opts)
    end
  end

  defp screens(_project, _roadmap, _entry, _server, _opts), do: :passed

  # The files the `gate:screens` stage wrote (it passed and left one per name, FAB-705.7): an
  # image as it is, a terminal text rendered in the terminal frame, an svg opened in the frame
  # of the surface. No page gate: no URL.
  defp stage_screens(project, roadmap, entry, opts) do
    capture = Keyword.get(opts, :capture, &Capture.png/3)
    dir = Gates.screens_dir(project.path, entry["id"])
    surface = Roadmap.surface(roadmap)
    pages = roadmap["quality"]["pages"]

    Enum.reduce_while(pages, {:screens, [], nil}, fn name, {:screens, done, nil} ->
      case stage_screen(dir, name, capture, surface) do
        {:ok, png} -> {:cont, {:screens, done ++ [%{page: name, width: nil, path: png}], nil}}
        {:error, reason} -> {:halt, {:review_inconclusive, {:capture, reason}}}
      end
    end)
  end

  defp stage_screen(dir, name, capture, surface) do
    png = Path.join(dir, name <> ".png")
    txt = Path.join(dir, name <> ".txt")

    cond do
      File.regular?(png) ->
        {:ok, png}

      File.regular?(txt) ->
        {page, viewport} = TerminalScreen.html(File.read!(txt))
        html = Path.join(dir, name <> ".html")
        File.write!(html, page)
        capture.(html, png, viewport: viewport)

      true ->
        capture.(Path.join(dir, name <> ".svg"), png, viewport: Surface.frame(surface))
    end
  end

  defp capture_screens(project, quality, entry, url, opts) do
    capture = Keyword.get(opts, :capture, &Capture.png/3)
    dir = Path.join(Review.directory(project, entry["id"]), "screens")
    File.mkdir_p!(dir)

    shots =
      for page <- List.wrap(quality["pages"] || "/"),
          width <- quality["widths"] || @screen_widths,
          do: %{page: page, width: width, path: Path.join(dir, "#{page_slug(page)}-#{width}.png")}

    shots
    |> Enum.reduce_while({:screens, []}, fn shot, {:screens, done} ->
      case capture.(url <> page_path(shot.page), shot.path,
             viewport: {shot.width, @screen_height}
           ) do
        {:ok, _png} -> {:cont, {:screens, done ++ [shot]}}
        {:error, reason} -> {:halt, {:review_inconclusive, {:capture, reason}}}
      end
    end)
    |> with_page_gate(project, quality, url, opts)
  end

  # With the app still up, the interface gate checks the same pages and widths (FAB-705.5); its
  # verdict travels to `Review.run/4`, which decides on a blocking finding without the model.
  # Option `:interface_page` replaces the gate's rendered-page half, for tests.
  defp with_page_gate({:screens, shots}, project, quality, url, opts) do
    gate_opts = opts |> Keyword.take([:interface_page]) |> Enum.map(fn {_, f} -> {:page, f} end)
    {:screens, shots, Review.page_gate(project, url, quality, gate_opts)}
  end

  defp with_page_gate(other, _project, _quality, _url, _opts), do: other

  defp page_path("/" <> _ = page), do: page
  defp page_path(page), do: "/" <> page

  defp page_slug(page) do
    case page |> String.replace(~r/[^A-Za-z0-9]+/, "-") |> String.trim("-") do
      "" -> "index"
      slug -> slug
    end
  end

  # The paid review, with the app already down. Anchored findings fail the milestone through the
  # same path as a gate: at most two correctives, one per kind (visual first).
  defp review(project, entry, screens, opts) do
    case Review.run(project, entry, screens, Keyword.take(opts, [:needle, :page_gate, :surface])) do
      :approved ->
        :passed

      {:rejected, findings} ->
        failures =
          for kind <- ~w(interface visual architecture),
              of_kind = Enum.filter(findings, &(&1.kind == kind)),
              of_kind != [],
              do: {:review, kind, of_kind, screens}

        {:failures, failures}

      {:inconclusive, reason} ->
        {:review_inconclusive, reason}
    end
  end

  # `{failures, inconclusive results}` of the quality gates, in the gates' order. The contract
  # the project's scripts read is written (and committed) before they run.
  defp gates(project, roadmap, entry, server) do
    case Gates.criteria(roadmap, entry, project.path) do
      [] ->
        {[], []}

      criteria ->
        _path = Gates.write_contract(roadmap, server && server.url, project.path, entry)
        _ = Conception.commit_artifacts(project, "quality gates")

        results =
          criteria
          |> Enum.reject(& &1.missing)
          |> run_gates(project.path)
          |> screens_delivered(roadmap, entry, project.path)

        Enum.reduce(Enum.reverse(criteria), {[], []}, &gate_verdict(&1, &2, results))
    end
  end

  # FAB-705.8: every milestone replays the WHOLE usage script, in the file's order, through the
  # same runner as the gates: a later task or phase that breaks a flow fails here, before the
  # paid review. A page entry runs only with the app up (no `serve`: it is skipped), with the
  # app's URL; a terminal entry (one with a `command`, FAB-705.9) launches its program itself,
  # with or without a server. A replay that fails is a `{:usage, criterion, result}` (its
  # corrective proves itself with that replay); a `tasks.json` that does not read, or that lost
  # an entry a `done` task replayed (the script never shrinks unnoticed), is a `{:usage_file,
  # file, problems}`, inspected. No file and no entry a done task replayed: nothing runs. The
  # third element is the real window's screens (`window_replay/5`).
  defp usage_script(project, entry, server) do
    file = usage_file(project)
    planned = replayed_by_done_tasks(project)

    case SimulatedUsers.read_tasks(project) do
      {:ok, %{tasks: tasks}} ->
        entries = usage_entries(tasks, server != nil)

        {failures, unproven, shots} =
          entries
          |> replay_usage(project, server, file)
          |> window_replay(project, entry, entries, file)

        ids = for %{"id" => id} <- tasks, do: id
        {failures ++ lost_entries(file, planned -- ids), unproven, shots}

      {:error, :enoent} ->
        {lost_entries(file, planned), [], []}

      {:error, reason} ->
        detail = "does not read as a list of usage tasks (#{inspect(reason)})"
        {[{:usage_file, file, [%{item: file, detail: detail}]}], [], []}
    end
  end

  # FAB-705.10: inside the approved hours (`SimulatedUsers.window_hours_now/1`), on Windows, and
  # only when every replay of today passed, the terminal entries run ONCE more in a real console
  # window (`window.py`: one warning for all of them, then it takes the keyboard). Passed: its
  # PNG go to the review. Failed: `{:usage, criterion, result}`, whose corrective proves itself
  # with the pseudoconsole replays (`fix/3`). Every run is a line of `<milestone>/window.md`.
  defp window_replay({[], []}, project, entry, entries, file) do
    ids = for {task, :terminal} <- entries, do: task["id"]
    hours = SimulatedUsers.window_hours_now()

    if ids != [] and hours != nil and match?({:win32, _}, :os.type()),
      do: run_window(project, entry, ids, hours, file),
      else: {[], [], []}
  end

  defp window_replay({failures, unproven}, _project, _entry, _entries, _file),
    do: {failures, unproven, []}

  defp run_window(project, entry, ids, hours, file) do
    _driver = SimulatedUsers.install_driver(project, :window)
    milestone = Review.directory(project, entry["id"])
    shots = Path.join(milestone, "window")

    criterion = %{
      text: "usage script in a real window: #{Enum.join(ids, ", ")}",
      command: SimulatedUsers.replay_command(ids, :window),
      checked: false,
      # 60 s of slack, the warning's 30 s and 60 s per entry: it carries no stage of its own.
      timeout: (60 + 30 + 60 * length(ids)) * 1000
    }

    env = [{"FACTORY_WINDOW_HOURS", hours}, {"FACTORY_WINDOW_SHOTS", shots}]
    [result] = Criteria.run([criterion], project.path, env: env)

    case result.state do
      :passed ->
        window_log(milestone, ids, "passed")
        {[], [], window_shots(shots, ids)}

      :failed ->
        window_log(milestone, ids, "failed")
        failure = %{gate: "usage:window", id: "window", driver: :window, file: file, shots: shots}
        {[{:usage, Map.merge(criterion, failure), result}], [], []}

      # Refused, cancelled or aborted says nothing of the delivery: the milestone goes on as if
      # there were no real window, unless its last result here failed (no phase closes on it).
      _not_run ->
        line = driver_line(result)
        held? = last_window_result(milestone) == "failed"
        window_log(milestone, ids, "not run: " <> line)
        Logger.warning("milestone #{entry["id"]}: the real-window replay did not run: #{line}")
        if held?, do: {[], [result], []}, else: {[], [], []}
    end
  end

  # The last `passed` or `failed` of `window.md` (a `not run` line proves nothing either way).
  defp last_window_result(milestone) do
    case File.read(Path.join(milestone, "window.md")) do
      {:ok, text} ->
        text
        |> String.split(~r/\r?\n/, trim: true)
        |> Enum.map(&(&1 |> String.split(": ", parts: 2) |> List.last()))
        |> Enum.filter(&(&1 in ["passed", "failed"]))
        |> List.last()

      {:error, _reason} ->
        nil
    end
  end

  defp window_shots(dir, ids) do
    for id <- ids,
        png = Path.join(dir, id <> ".png"),
        File.regular?(png),
        do: %{page: "window:" <> id, width: nil, path: png}
  end

  defp window_log(milestone, ids, outcome) do
    File.mkdir_p!(milestone)

    at =
      NaiveDateTime.local_now() |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_iso8601()

    line = "- #{at} #{Enum.join(ids, " ")}: #{outcome}\n"
    File.write!(Path.join(milestone, "window.md"), line, [:append])
  end

  # The driver's last word (`window-driver: refused: ...`), or what kept it from running at all.
  defp driver_line(result) do
    result.output
    |> String.split(~r/\r?\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&String.starts_with?(&1, "window-driver:"))
    |> Enum.reject(&(&1 == "window-driver: started"))
    |> List.last()
    |> Kernel.||(inspect(result.refusal || result.class || result.state))
  end

  defp usage_file(project),
    do: Path.join(Path.relative_to(SimulatedUsers.directory(project), project.path), "tasks.json")

  # The entries of the usage script the milestone repeats, each with its driver: an entry with a
  # text `id`; terminal when it has a `command`, else a page, which needs the app (`serve?`).
  defp usage_entries(tasks, serve?) do
    tasks
    |> Enum.filter(&match?(%{"id" => id} when is_binary(id), &1))
    |> Enum.map(&{&1, if(Map.has_key?(&1, "command"), do: :terminal, else: :page)})
    |> Enum.reject(fn {_task, driver} -> driver == :page and not serve? end)
  end

  # The text and command of an entry's replay, the same at the milestone and in a corrective.
  defp usage_criterion(task, driver) do
    %{
      text: "usage script: #{task["goal"]} (#{task["id"]})",
      command: SimulatedUsers.replay_command(task["id"], driver)
    }
  end

  defp lost_entries(_file, []), do: []

  defp lost_entries(file, ids) do
    detail =
      "misses #{Enum.join(ids, ", ")}, replayed by a done task: put them back (an entry is " <>
        "never deleted)"

    [{:usage_file, file, [%{item: file, detail: detail}]}]
  end

  # The ids the executed criteria of the project's `done` tasks replayed, by either driver.
  defp replayed_by_done_tasks(project) do
    from(c in Criterion,
      join: t in Task,
      on: t.id == c.task_id,
      where: t.project_id == ^project.id and t.status == :done and c.level == :executed,
      select: c.command
    )
    |> Repo.all()
    |> Enum.flat_map(fn command ->
      case SimulatedUsers.replay_id(command) do
        {:ok, id} -> [id]
        :error -> []
      end
    end)
    |> Enum.uniq()
  end

  defp replay_usage([], _project, _server, _file), do: {[], []}

  defp replay_usage(tasks, project, server, file) do
    tasks
    |> Enum.map(&elem(&1, 1))
    |> Enum.uniq()
    |> Enum.each(&SimulatedUsers.install_driver(project, &1))

    criteria =
      Enum.map(tasks, fn {task, driver} ->
        Map.merge(usage_criterion(task, driver), %{
          gate: "usage:" <> task["id"],
          checked: false,
          id: task["id"],
          goal: task["goal"],
          driver: driver,
          file: file
        })
      end)

    env = if server, do: [{"FACTORY_APP_URL", server.url}], else: []

    results =
      criteria
      |> Enum.map(&Map.take(&1, [:text, :command, :checked]))
      |> Suite.with_stage_timeouts(project.path)
      |> Criteria.run(project.path, timeout: Suite.default_timeout(), env: env)

    criteria
    |> Enum.zip(results)
    |> Enum.reduce({[], []}, fn
      {_criterion, %{state: :passed}}, acc -> acc
      {criterion, %{state: :failed} = result}, {f, u} -> {f ++ [{:usage, criterion, result}], u}
      {_criterion, result}, {f, u} -> {f, u ++ [result]}
    end)
  end

  # A `gate:screens` that passed and left a name without its file did not deliver (FAB-705.7).
  defp screens_delivered(
         %{"screens" => %{state: :passed} = result} = results,
         roadmap,
         entry,
         root
       ) do
    case Gates.missing_screens(roadmap, entry, root) do
      [] ->
        results

      names ->
        output = "#{result.output || ""}\n" <> Gates.undelivered_screens(names)

        Map.put(results, "screens", %{result | state: :failed, class: :delivery, output: output})
    end
  end

  defp screens_delivered(results, _roadmap, _entry, _root), do: results

  defp gate_verdict(criterion, {failures, unproven}, results) do
    case Map.get(results, criterion.gate) do
      nil -> {[{:missing_gate, criterion} | failures], unproven}
      %{state: :passed} -> {failures, unproven}
      %{state: :failed} = result -> {[{:gate, criterion, result} | failures], unproven}
      result -> {failures, [result | unproven]}
    end
  end

  # `gate => result`, with the suite's time limit like the roadmap command.
  defp run_gates([], _root), do: %{}

  defp run_gates(criteria, root) do
    results =
      criteria
      |> Enum.map(&%{text: &1.text, command: &1.command, checked: false})
      |> Suite.with_stage_timeouts(root)
      |> Criteria.run(root, timeout: Suite.default_timeout())

    criteria |> Enum.map(& &1.gate) |> Enum.zip(results) |> Map.new()
  end

  # The milestone of the LAST phase of a software roadmap (the one whose approval makes every
  # phase done) also checks the delivery package (`Factory.Delivery`): it is code of the
  # factory, not a command of the project, because it needs more than one file and depends on
  # the project's language. Option `:delivery` (`root -> :ok | {:failed, problems}`) replaces it
  # in tests.
  defp package(project, roadmap, entry, opts) do
    if Tracks.for_domain(project.domain) == :software and last_phase?(project, roadmap, entry) do
      Keyword.get(opts, :delivery, &Delivery.check/1).(project.path)
    else
      :ok
    end
  end

  @doc """
  Is phase `version` the LAST of the project's roadmap: every other phase `done` (the fact the
  delivery package is asked on, FAB-707.9 reuses it)? `false` with no roadmap or for a version
  the roadmap does not have. Not the database's `position`: each phase plan inserts its own row,
  so the one being planned or audited is always the largest there.
  """
  @spec last_phase?(Project.t(), String.t()) :: boolean()
  def last_phase?(%Project{} = project, version) do
    with {:ok, roadmap} <- roadmap(project),
         {:ok, entry} <- find_phase(roadmap, version) do
      last_phase?(project, roadmap, entry)
    else
      _ -> false
    end
  end

  defp last_phase?(project, roadmap, entry) do
    state = state(project)

    Enum.all?(roadmap["phases"], fn phase ->
      phase["id"] == entry["id"] or get_in(state, ["phases", phase["id"], "status"]) == "done"
    end)
  end

  # The milestone could not be decided (timeout, broken tool, refused command): that says
  # nothing about the delivery, so it counts no failure and asks no correction. The job runs
  # again later.
  defp unproven(project, entry, verdict) do
    update_phase(project, entry["id"], fn e ->
      Map.put(e, "last_milestone_inconclusive", failure_record(entry, verdict))
    end)

    {:ok, :milestone_inconclusive}
  end

  # A failed milestone: the failure is counted ONCE, however many gates failed, and recorded
  # (`"failures"` has one entry per failure; the other keys are the first one's); below the
  # limit (the phase's: the config plus the operator's allowance, FAB-407.26) ONE corrective
  # task per failure is born in the phase (their completion closes the
  # phase again), at the limit the rest of the roadmap is reassessed ONCE (a phase already
  # `reassessed` pays no second critic, FAB-407.15) and no corrective is born. The reassessment
  # is a queued job, not an inline call: a quota wall waits instead of dropping it (FAB-407.15).
  # A failure is the roadmap command's verdict (`{:failed, result}` / `:failed`), `{:server,
  # result}`, `{:gate, criterion, result}`, `{:missing_gate, criterion}`, `{:delivery,
  # problems}`, `{:usage, criterion, result}` (a usage script replay), `{:usage_file, file,
  # problems}` or the review's `{:review, kind, findings, screens}`. Every corrective also replays
  # the usage script entries that did not fail at this milestone (`passed_replays/2`, R-U27).
  defp failed(project, entry, failures, opts) do
    records = Enum.map(failures, &failure_record(entry, &1))
    record = Map.put(hd(records), "failures", records)
    before = Map.get(state(project)["phases"], entry["id"], %{})
    below? = Map.get(before, "milestone_failures", 0) + 1 < milestone_limit(before)

    # The correctives exist BEFORE the failure counts: in between, the phase would be all `done`
    # at the next attempt with no job, and the reconciler would run that milestone without them.
    if below? do
      replays = passed_replays(project, failures)

      failures
      |> Enum.zip(records)
      |> Enum.each(fn {failure, rec} ->
        corrective(project, entry, fix(entry, failure, rec), replays)
      end)
    end

    _ =
      update_phase(project, entry["id"], fn e ->
        e
        |> Map.update("milestone_failures", 1, &(&1 + 1))
        |> Map.put("last_milestone_failure", record)
      end)

    _ =
      cond do
        below? ->
          :corrected

        before["reassessed"] ->
          :already_reassessed

        true ->
          insert(Worker.reassess_job(project.id, entry["id"]), opts)
      end

    {:ok, :milestone_failed}
  end

  # The replay criteria of the usage script entries the milestone repeats (`usage_entries/2`;
  # a page entry only with `serve` declared), less the ones that failed at this milestone: each
  # has its own corrective, whose criterion is that replay. `[]` when the file does not read.
  defp passed_replays(project, failures) do
    failed = for {:usage, criterion, _result} <- failures, do: criterion.id
    serve? = match?({:ok, _spec}, Server.declared(project.path))

    case SimulatedUsers.read_tasks(project) do
      {:ok, %{tasks: tasks}} ->
        for {task, driver} <- usage_entries(tasks, serve?),
            task["id"] not in failed,
            do: Map.put(usage_criterion(task, driver), :level, :executed)

      {:error, _reason} ->
        []
    end
  end

  # What the corrective task is made of. The milestone command proves itself with that command;
  # a delivery package has no command of the project that proves it, so each problem becomes an
  # `:inspected` criterion (the verifier inspects it, the milestone checks the package again when
  # the phase closes again) and the package files join the areas.
  @ci_file Factory.Management.Paths.ci()

  defp fix(entry, {:delivery, problems}, record) do
    %{
      title: "#{entry["id"]} fix: delivery package",
      milestone_title: "fix: delivery package",
      goal: "Complete the delivery package of phase #{entry["id"]}, the last of the roadmap.",
      context: package_context(entry, record),
      criteria:
        Enum.map(problems, &%{text: "#{&1.item}: #{&1.detail}", command: nil, level: :inspected}),
      extra_areas: Delivery.package_files()
    }
  end

  # A gate proves itself with its own stage's command; a stage the foundation did not declare
  # has no command yet, so declaring it is inspected and `ci.json` joins the areas; an app that
  # does not start is fixed in the app and in its `serve` declaration.
  defp fix(entry, {:gate, criterion, _result}, record) do
    %{
      title: "#{entry["id"]} fix: gate #{criterion.gate}",
      milestone_title: "fix: gate #{criterion.gate}",
      goal:
        "Make the quality gate #{criterion.gate} of phase #{entry["id"]} pass: #{criterion.text}.",
      context: gate_context(entry, criterion, record),
      criteria: [%{text: criterion.text, command: criterion.command, level: :executed}],
      extra_areas: []
    }
  end

  # The real window takes the keyboard: its command never becomes a task's criterion. The
  # corrective proves itself with the pseudoconsole replays (`with_replays/3`), and the next
  # milestone runs the window again (FAB-705.10).
  defp fix(entry, {:usage, %{driver: :window} = criterion, _result}, record) do
    %{
      title: "#{entry["id"]} fix: usage in a real window",
      milestone_title: "fix: usage in a real window",
      goal:
        "Make the terminal entries of the usage script reach their success in a real console " <>
          "window at the milestone of phase #{entry["id"]}, as they do in the pseudoconsole.",
      context: """
      The milestone of phase #{entry["id"]} replayed the terminal entries of the usage script
      `#{criterion.file}` in a real console window, with real keys, and some did not reach their
      success; in the pseudoconsole they all passed. The criteria below are those replays;
      the real-window replay runs again at the next milestone.

      Screens of the window: #{criterion.shots}

      Command: `#{record["command"]}`
      Exit status: #{inspect(record["exit_status"])}

      Last output:
      #{record["output_tail"]}
      """,
      criteria: [],
      extra_areas: [criterion.file]
    }
  end

  # A replay is an entry of the usage script repeated by the factory's driver, not a stage of
  # the project: its corrective proves itself with the same replay and owns the script file.
  defp fix(entry, {:usage, criterion, _result}, record) do
    %{
      title: "#{entry["id"]} fix: usage #{criterion.id}",
      milestone_title: "fix: usage #{criterion.id}",
      goal:
        "Make the entry #{criterion.id} of the usage script pass again at the milestone of " <>
          "phase #{entry["id"]}: #{criterion.goal}.",
      context: usage_context(entry, criterion, record),
      criteria: [%{text: criterion.text, command: criterion.command, level: :executed}],
      extra_areas: [criterion.file]
    }
  end

  defp fix(entry, {:usage_file, file, problems}, record) do
    %{
      title: "#{entry["id"]} fix: usage script file",
      milestone_title: "fix: usage script file",
      goal: "Make the usage script #{file} of phase #{entry["id"]} whole again.",
      context: """
      The milestone of phase #{entry["id"]} replays every entry of the usage script `#{file}`,
      and that file is wrong:

      #{record["output_tail"]}

      An entry a closed task replayed stays in the file: it is never deleted nor emptied.
      """,
      criteria:
        Enum.map(problems, &%{text: "#{&1.item}: #{&1.detail}", command: nil, level: :inspected}),
      extra_areas: [file]
    }
  end

  defp fix(entry, {:missing_gate, criterion}, record) do
    stage = Gates.stage_name(criterion.gate)

    %{
      title: "#{entry["id"]} fix: declare #{stage}",
      milestone_title: "fix: declare #{stage}",
      goal:
        "Declare the quality gate #{criterion.gate} of phase #{entry["id"]}: #{criterion.text}.",
      context: gate_context(entry, criterion, record),
      criteria: [
        %{text: "declare the stage #{stage} in #{@ci_file}", command: nil, level: :inspected}
      ],
      extra_areas: [@ci_file]
    }
  end

  defp fix(entry, {:server, _result}, record) do
    %{
      title: "#{entry["id"]} fix: the app does not start",
      milestone_title: "fix: the app does not start",
      goal:
        "Make the app of phase #{entry["id"]} start and answer on the port of its serve stage.",
      context: corrective_context(entry, record),
      criteria: [
        %{
          text:
            "the app declared in the serve stage of #{@ci_file} starts and answers on its port",
          command: nil,
          level: :inspected
        }
      ],
      extra_areas: [@ci_file]
    }
  end

  # The interface gate's findings (rule, page, width) were the code's verdict, and so is the
  # corrective's: the milestone row titled `fix: interface gate` makes it the owner of those
  # findings (`interface_corrective/1`), and its verifier's mechanical pass puts the app up and
  # runs the same `Factory.Milestone.Review.page_gate/4` on the same pages and widths, one
  # implicit criterion (`Factory.Queue.Worker.MechanicalPass`). The `:judged` criteria only tell
  # the builder what to fix.
  defp fix(entry, {:review, "interface", findings, screens}, _record) do
    %{
      title: "#{entry["id"]} fix: interface gate",
      milestone_title: @interface_fix,
      goal: "Make the pages of phase #{entry["id"]}'s milestone pass the interface gate.",
      context: """
      The interface gate (`Factory.InterfaceGate`, rendered page at every page and width of the
      roadmap's `quality`) failed the milestone of phase #{entry["id"]}. A rule that the approved
      direction breaks on purpose is ignored with a reason in `_management/interface-gate.json`.

      Findings:
      #{Enum.map_join(findings, "\n", &"- #{&1.what}")}

      Screens:
      #{Enum.map_join(screens, "\n", &"- `#{&1.page}` at #{&1.width} px: #{&1.path}")}
      """,
      criteria:
        Enum.map(findings, &%{text: "#{&1.what} Fix: #{&1.fix}", command: nil, level: :judged}),
      extra_areas: []
    }
  end

  # One corrective per kind of anchored finding, one `:judged` criterion per finding; the rubric
  # the verifier closes them against is the findings' anchors, with the screens in the context.
  defp fix(entry, {:review, kind, findings, screens}, _record) do
    %{
      title: "#{entry["id"]} fix: #{kind} review",
      milestone_title: "fix: #{kind} review",
      goal: "Fix what the #{kind} review of phase #{entry["id"]}'s milestone found.",
      context: review_context(entry, kind, findings, screens),
      criteria:
        Enum.map(findings, &%{text: "#{&1.what} Fix: #{&1.fix}", command: nil, level: :judged}),
      extra_areas: []
    }
  end

  defp fix(entry, _failure, record) do
    criterion = entry["milestone"]["criterion"]

    %{
      title: "#{entry["id"]} fix: #{criterion}",
      milestone_title: "fix: #{criterion}",
      goal: "Make the milestone of phase #{entry["id"]} pass: #{criterion}.",
      context: corrective_context(entry, record),
      criteria: [%{text: criterion, command: record["command"], level: :executed}],
      extra_areas: []
    }
  end

  # The corrective task works on the files the phase's tasks already own (plus the fix's own),
  # and is cited by a milestone row of the phase: the phase is not closed until it is done, and
  # finishing it enqueues the closing again (`maybe_enqueue/2`). Whatever the fix, its criteria
  # are followed by the `replays` it does not carry yet (R-U27): a fix that changes a screen an
  # entry reads breaks inside the task, not at the next milestone (maybe the limit's).
  defp corrective(project, entry, fix, replays) do
    fix = with_replays(fix, replays, usage_file(project))

    with %Phase{} = phase <- Repo.get_by(Phase, project_id: project.id, version: entry["id"]) do
      cited = Repo.all(from(m in Milestone, where: m.phase_id == ^phase.id, select: m.task_code))

      areas =
        Repo.all(
          from(a in Area,
            join: t in Task,
            on: t.id == a.task_id,
            where: t.project_id == ^project.id and t.code in ^cited,
            distinct: true,
            order_by: a.path,
            select: a.path
          )
        )

      areas = Enum.uniq(areas ++ fix.extra_areas)

      Repo.transaction(fn ->
        insert_corrective(project, phase, fix, cited, areas, entry["milestone"]["command"])
      end)
    end
  end

  defp with_replays(fix, replays, file) do
    own = Enum.map(fix.criteria, & &1.command)

    case Enum.reject(replays, &(&1.command in own)) do
      [] ->
        fix

      added ->
        %{
          fix
          | criteria: fix.criteria ++ added,
            extra_areas: fix.extra_areas ++ [file],
            context: fix.context <> "
" <> replays_paragraph(file)
        }
    end
  end

  defp replays_paragraph(file) do
    """
    The last criteria replay the entries of the usage script `#{file}` that did not fail at this
    milestone, and the milestone replays them again. When this fix changes on purpose what an
    entry reads or presses (text on the screen, a key, an accessible name), update that entry in
    this same task. An entry is never deleted nor emptied, and the driver file is not edited.
    """
  end

  # The milestone ran its gates and replays with the app of the `serve` stage up: a corrective
  # that proves itself with one of them runs with the app up too, in the task's verifier
  # (`needs_app`, R-E3e); a terminal replay launches its own program (FAB-705.9). The roadmap
  # command runs with the app down, as the suite does, unless it runs a gate stage (R-Z50).
  defp insert_corrective(project, phase, fix, cited, areas, command) do
    code = next_code(project)

    task =
      %Task{}
      |> Task.changeset(%{
        project_id: project.id,
        code: code,
        title: fix.title,
        goal: fix.goal,
        context: fix.context,
        status: :ready,
        priority: :high
      })
      |> Repo.insert!()

    for path <- areas,
        do: Repo.insert!(Area.changeset(%Area{}, %{task_id: task.id, path: path}))

    needs_app = match?({:ok, _spec}, Server.declared(project.path))
    gates = Gates.gate_commands(project.path)

    for criterion <- fix.criteria do
      attrs =
        criterion
        |> Map.put(:task_id, task.id)
        |> Map.put(
          :needs_app,
          needs_app and criterion.level == :executed and
            SimulatedUsers.replay_driver(Map.get(criterion, :command)) != :terminal and
            (Map.get(criterion, :command) != command or Gates.runs_gate?(command, gates))
        )

      Repo.insert!(Criterion.changeset(%Criterion{}, attrs))
    end

    Repo.insert!(
      Milestone.changeset(%Milestone{}, %{
        phase_id: phase.id,
        title: fix.milestone_title,
        task_code: code,
        position: length(cited) + 1,
        corrective: true
      })
    )

    task
  end

  defp corrective_context(entry, record) do
    """
    The milestone of phase #{entry["id"]} ("#{entry["milestone"]["criterion"]}") failed.

    Command: `#{record["command"]}`
    Exit status: #{inspect(record["exit_status"])}

    Last output:
    #{record["output_tail"]}
    """
  end

  defp review_context(entry, kind, findings, screens) do
    """
    The #{kind} review of the milestone of phase #{entry["id"]} rejected it. Its report is
    `_management/conception/milestones/#{entry["id"]}/review.md`; the doctrine it judged with is
    the milestone review rubric (hierarchy, spacing, palette, typography and components of the
    chosen tile, empty/loading/error states, coherence between widths; layers and decisions
    respected, nothing reimplemented of what the MAP says exists).

    Findings:
    #{Enum.map_join(findings, "
", &review_finding/1)}

    Screens:
    #{Enum.map_join(screens, "
", &Review.screen_line/1)}

    ## Rubric
    #{Enum.map_join(findings, "
", &"- #{&1.anchor}: #{&1.what}")}
    """
  end

  defp review_finding(f),
    do: "- #{finding_where(f)}: #{f.what} Fix: #{f.fix} (anchor: #{f.anchor})"

  # A rubric score or the craft judge speaks of the whole phase, not of one page.
  defp finding_where(%{page: page}) when page in [nil, ""], do: "every screen"
  defp finding_where(%{page: page, width: nil}), do: "`#{page}`"
  defp finding_where(%{page: page, width: width}), do: "`#{page}` at #{width} px"

  defp gate_context(entry, criterion, record) do
    """
    The quality gate #{criterion.gate} of phase #{entry["id"]} failed: #{criterion.text}.

    The gate is the stage `#{Gates.stage_name(criterion.gate)}` of `#{@ci_file}`, a script of the
    project (Playwright, `@axe-core/playwright`, Lighthouse or equivalent in `devDependencies`)
    that reads the URL, the widths, the pages, the flows and the limits from
    `_management/conception/quality-gates.json`, written by the factory before every milestone.

    Command: `#{record["command"]}`
    Exit status: #{inspect(record["exit_status"])}

    Last output:
    #{record["output_tail"]}
    """
  end

  defp usage_context(entry, criterion, record) do
    where =
      case criterion.driver do
        :terminal -> "in the real program, inside a pseudoconsole"
        :page -> "on the running app"
      end

    """
    The entry `#{criterion.id}` of the usage script `#{criterion.file}` ("#{criterion.goal}")
    failed at the milestone of phase #{entry["id"]}. The factory's driver replays it #{where}.
    It passed when its task closed and fails now.

    Fix the program when the flow broke. Change the entry ONLY when the screen it reads changed
    on purpose, by a task of the plan. The entry is never deleted nor emptied, and the driver
    file is not edited.

    Command: `#{record["command"]}`
    Exit status: #{inspect(record["exit_status"])}

    Last output:
    #{record["output_tail"]}
    """
  end

  defp package_context(entry, record) do
    """
    The milestone of phase #{entry["id"]}, the last of the roadmap, passed its command, but the
    delivery package is incomplete. Every item below must hold when the phase closes again:

    #{record["output_tail"]}

    The package: DEPLOY.md with the deployment step by step (at least 3 numbered steps);
    .env.example declaring every environment variable the code reads (`NAME=`, not commented);
    a CI (.github/workflows/ci.yml); CHECKLIST.md, one page, with what only the human does
    (accounts, keys, domain, store, privacy law); a `## Maintenance` section in README.md saying
    how to ask for a change and report a defect with `mix factory.plan`.
    """
  end

  defp next_code(project) do
    number =
      from(t in Task, where: t.project_id == ^project.id, select: t.code)
      |> Repo.all()
      |> Enum.map(fn code ->
        case Regex.run(~r/^T-(\d+)/i, code) do
          [_, n] -> String.to_integer(n)
          _other -> 0
        end
      end)
      |> Enum.max(fn -> 0 end)

    "T-#{(number + 1) |> Integer.to_string() |> String.pad_leading(3, "0")}"
  end

  # `:passed`, `{:failed, result}` / `:failed`, or `{:inconclusive, result}` / `:inconclusive`
  # (timeout, broken tool, refused command: nothing was proven). The command gets the suite's
  # time limit (the `tests` stage's `timeout_ms`, ten minutes by default), not the short one of
  # a task criterion.
  defp milestone(project, entry, opts) do
    case Keyword.get(opts, :milestone) do
      fun when is_function(fun, 2) ->
        fun.(project, entry)

      nil ->
        %{"criterion" => text, "command" => command} = entry["milestone"]

        criteria =
          Suite.with_stage_timeouts(
            [%{text: text, command: command, checked: false}],
            project.path
          )

        case Criteria.run(criteria, project.path, timeout: Suite.default_timeout()) do
          [%{state: :passed}] -> :passed
          [%{state: :failed} = result] -> {:failed, result}
          [result] -> {:inconclusive, result}
          _ -> :inconclusive
        end
    end
  end

  @tail_lines 40

  # What the next reader needs to know WHY the milestone failed: the state file used to show
  # only the counter.
  defp failure_record(entry, {:usage_file, _file, problems}),
    do: entry |> failure_record({:delivery, problems}) |> Map.put("gate", "usage")

  defp failure_record(entry, {:usage, criterion, result}),
    do: entry |> failure_record({:failed, result}) |> Map.put("gate", criterion.gate)

  defp failure_record(_entry, {:delivery, problems}) do
    %{
      "gate" => "delivery",
      "command" => nil,
      "exit_status" => nil,
      "output_tail" => Enum.map_join(problems, "\n", &"- #{&1.item}: #{&1.detail}"),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp failure_record(entry, {:gate, criterion, result}),
    do: entry |> failure_record({:failed, result}) |> Map.put("gate", criterion.gate)

  defp failure_record(entry, {:server, result}),
    do: entry |> failure_record({:failed, result}) |> Map.put("gate", "serve")

  defp failure_record(_entry, {:review, kind, findings, _screens}) do
    %{
      "gate" => "review:" <> kind,
      "command" => nil,
      "exit_status" => nil,
      "output_tail" => Enum.map_join(findings, "
", &"#{&1.what} (anchor: #{&1.anchor})"),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp failure_record(_entry, {:review_inconclusive, reason}) do
    %{
      "gate" => "review",
      "command" => nil,
      "exit_status" => nil,
      "output_tail" => "the milestone review could not decide: #{inspect(reason)}",
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp failure_record(_entry, {:missing_gate, criterion}) do
    %{
      "gate" => criterion.gate,
      "missing" => true,
      "command" => nil,
      "exit_status" => nil,
      "output_tail" =>
        "the stage #{Gates.stage_name(criterion.gate)} is not declared in #{@ci_file}",
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp failure_record(_entry, {kind, result}) when kind in [:failed, :inconclusive] do
    output =
      case result.refusal do
        nil -> result.output
        reason -> "command refused by the allowlist: #{reason}"
      end

    %{
      "command" => result.command,
      "exit_status" => result.exit_status,
      "output_tail" =>
        (output || "") |> String.split("\n") |> Enum.take(-@tail_lines) |> Enum.join("\n"),
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp failure_record(entry, _failed) do
    %{
      "command" => get_in(entry, ["milestone", "command"]),
      "exit_status" => nil,
      "output_tail" => "",
      "at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  defp advance(project, roadmap, entry, opts) do
    state = state(project)

    eligible = eligible_phases(roadmap, state)
    done? = &(get_in(state, ["phases", &1["id"], "status"]) == "done")

    cond do
      eligible != [] ->
        [next | others] = eligible
        # The others wait their turn in the 1-wide `planning` queue.
        Enum.each(others, &insert(Worker.plan_job(project.id, &1["id"]), opts))
        with {:ok, result} <- plan_phase(project, next["id"], opts), do: {:ok, :planned, result}

      Enum.all?(roadmap["phases"], done?) ->
        if state["delivery"] == "ready", do: {:ok, :already_closed}, else: deliver(project, entry)

      true ->
        {:ok, :waiting}
    end
  end

  # Every phase not yet planned whose dependencies are all done.
  defp eligible_phases(roadmap, state) do
    Enum.filter(roadmap["phases"], fn phase ->
      not Map.has_key?(state["phases"], phase["id"]) and
        Enum.all?(phase["depends_on"], &(get_in(state, ["phases", &1, "status"]) == "done"))
    end)
  end

  defp deliver(project, entry) do
    {:ok, project} =
      project |> Project.changeset(%{conception_state: "delivery_ready"}) |> Repo.update()

    save_state(project, Map.put(state(project), "delivery", "ready"))

    Events.emit([:factory, :roadmap, :delivery_ready], %{}, %{
      project_id: project.id,
      last_phase: entry["id"]
    })

    {:ok, :delivery_ready}
  end

  @doc "Replanned tasks of a phase entry (cancelled tasks whose base code belongs to the phase)."
  @spec replans(Project.t(), map()) :: non_neg_integer()
  def replans(%Project{id: id}, entry) do
    codes = Map.get(entry, "tasks", [])

    from(t in Task, where: t.project_id == ^id and t.status == :cancelled, select: t.code)
    |> Repo.all()
    |> Enum.count(fn code -> Regex.replace(~r/[A-Za-z]+$/, code, "") in codes end)
  end

  # --- the living roadmap ---------------------------------------------------------------

  @doc """
  The critic (Opus) reassesses ONLY the phases not yet planned. Completed and in-progress
  phases are kept verbatim; the merged roadmap is validated again before `roadmap.json` is
  rewritten (the raw answer is kept in `roadmap-reassess-raw-<n>.txt`). Returns
  `{:ok, %{scope_changed: boolean, phases: [id]}}`, `{:ok, :nothing_to_reassess}` or
  `{:error, reason}`, writing nothing on error. Options: `:needle`, `:model`.
  """
  @spec reassess(Project.t(), String.t(), String.t(), keyword()) ::
          {:ok, map() | atom()} | {:error, term()}
  def reassess(%Project{} = project, phase_id, reason, opts \\ []) do
    with {:ok, roadmap} <- roadmap(project) do
      state = state(project)

      {frozen, open} =
        Enum.split_with(roadmap["phases"], &Map.has_key?(state["phases"], &1["id"]))

      if open == [] do
        mark_reassessed(project, phase_id)
        {:ok, :nothing_to_reassess}
      else
        ask_critic(project, phase_id, reason, frozen, open, opts)
      end
    end
  end

  defp ask_critic(project, phase_id, reason, frozen, open, opts) do
    message = """
    Phase #{phase_id} of the roadmap is in trouble: #{reason}.

    Completed or in-progress phases (FROZEN, do not repeat them):
    #{Jason.encode!(frozen)}

    Phases still to come (rewrite these, and only these):
    #{Jason.encode!(open)}

    Reassess whether the remaining phases still make sense. Answer with ONE json block:
    {"phases": [<the remaining phases, same fields as above, 8 to 12 planned_tasks each>],
     "scope_changed": false, "rationale": "..."}
    Set "scope_changed" to true ONLY when the product scope (what the user gets) changes.
    """

    request = %Request{
      model: Keyword.get(opts, :model, config().critic),
      role: "planner",
      prefix: [
        %Block{
          text: "You are the critic of a project roadmap. Be concrete and conservative.",
          cache_breakpoint: true
        }
      ],
      messages: [%{role: :user, content: message}],
      tools: [],
      max_turns: 10
    }

    with {:ok, response} <- chat(request, project, phase_id, opts),
         raw = answer_text(response),
         :ok <- keep_raw(project, raw),
         {:ok, %{"phases" => new} = answer} <- decode(raw),
         {:ok, merged} <- Roadmap.validate(keep_quality(%{"phases" => frozen ++ new}, project)),
         :ok <- keeps_frozen(frozen, merged["phases"]) do
      File.write!(file(project, "roadmap.json"), Json.encode!(merged))
      _ = Conception.commit_artifacts(project, "roadmap reassessed")
      mark_reassessed(project, phase_id)
      changed = answer["scope_changed"] == true
      if changed, do: call_human(project, phase_id)
      {:ok, %{scope_changed: changed, phases: Enum.map(new, & &1["id"])}}
    end
  end

  # The quality limits are the concept's, not the critic's (FAB-705.3): the ones of the current
  # roadmap go back in before validating, whatever the answer said, so a reassessment neither
  # changes nor loses them. The surface too (FAB-407.23): the current one, read as an old roadmap
  # reads it, so a roadmap written before the field is not refused for it on reassessment.
  defp keep_quality(merged, project) do
    current =
      case roadmap(project) do
        {:ok, current} -> current
        _none -> merged
      end

    merged = Map.put(merged, "surface", Atom.to_string(Roadmap.surface(current)))

    case current do
      %{"quality" => quality} -> Map.put(merged, "quality", quality)
      _none -> merged
    end
  end

  # The critic's spend is a planning run (FAB-407.15), recorded BEFORE the answer is read: an
  # unreadable answer and a session cut by the quota wall were paid all the same.
  defp chat(request, project, phase_id, opts) do
    provider_opts = opts |> Keyword.take([:needle]) |> Keyword.put(:root, project.path)

    case Provider.chat_paid(request, provider_opts) do
      {:ok, response} ->
        record_spend(project, phase_id, request.model, response.usage)
        {:ok, response}

      {:error, {:with_usage, reason, usage}} ->
        record_spend(project, phase_id, request.model, usage)
        {:error, {:provider, reason}}

      {:error, reason} ->
        {:error, {:provider, reason}}
    end
  end

  defp record_spend(project, phase_id, model, usage) do
    {:ok, record} = CostUsage.to_record(model, usage, dispatch_id: 0, turn: 1)

    _ =
      %PlanningRun{}
      |> PlanningRun.changeset(%{
        project_id: project.id,
        reason: "roadmap reassessment, phase #{phase_id}",
        model: model,
        responses: 1,
        cost_usd: record.cost_usd
      })
      |> Repo.insert()

    :ok
  end

  defp answer_text(response) do
    response.blocks
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", &(&1[:text] || ""))
  end

  defp keep_raw(project, raw) do
    n = System.unique_integer([:positive, :monotonic])
    File.mkdir_p!(Conception.directory(project))
    File.write!(file(project, "roadmap-reassess-raw-#{n}.txt"), raw)
    _ = Conception.commit_artifacts(project, "roadmap reassessment answer")
    :ok
  end

  defp decode(raw) do
    case JsonAnswer.decode(raw, "phases") do
      {:ok, map} -> {:ok, map}
      {:error, _reason} -> {:error, {:unreadable, :critic}}
    end
  end

  defp keeps_frozen(frozen, merged) do
    if Enum.take(merged, length(frozen)) == frozen,
      do: :ok,
      else: {:error, :frozen_phase_changed}
  end

  defp mark_reassessed(project, phase_id) do
    update_phase(project, phase_id, &Map.put(&1, "reassessed", true))
  end

  defp call_human(project, phase_id) do
    save_state(project, Map.put(state(project), "scope_review", "pending"))

    Events.emit([:factory, :roadmap, :scope_review], %{}, %{
      project_id: project.id,
      phase: phase_id
    })
  end

  @doc """
  The human confirms the changed scope; planning resumes: every phase that is eligible now
  (dependencies done, not planned) is queued for planning.
  """
  @spec confirm_scope(Project.t(), keyword()) :: :ok
  def confirm_scope(%Project{} = project, opts \\ []) do
    state = save_state(project, Map.delete(state(project), "scope_review"))

    case roadmap(project) do
      {:ok, roadmap} ->
        Enum.each(
          eligible_phases(roadmap, state),
          &insert(Worker.plan_job(project.id, &1["id"]), opts)
        )

      {:error, _reason} ->
        :ok
    end
  end
end
