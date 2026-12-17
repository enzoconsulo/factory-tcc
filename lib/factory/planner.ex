defmodule Factory.Planner do
  @moduledoc """
  Turns a natural-language request into a graph of tasks - 8 to 12 on a new project, 1 to 12
  when the project already has a `done` task (FAB-407.3) - written to the database in a single
  transaction, or nothing is written.

  The plan comes back as a ```` ```json ```` code block in the agent's LAST message (format
  defined in `priv/doctrine/planner.md`), not through `report_result`, whose fields describe a
  build report. This module extracts and validates that block after the provider answers.

  It calls `Factory.Provider.chat/2` directly rather than `Factory.Agents.Loop`: for the
  `:full_agent` family the loop does not keep the final text where the plan lives, and planning
  needs no factory tool loop (exploration runs inside a single adapter session).

  Every task, area, criterion, dependency and specialist (the `team`, FAB-707.6) enters one
  `Ecto.Multi`. A response without valid JSON, a task count outside the accepted range, an area ending in
  `/` (a directory), a dependency cycle, a `base` id outside the catalog or a task pointing at
  a specialist that was not composed, or a criterion that runs a file only a later task creates
  (`Factory.Planner.CriterionFiles`), is refused BEFORE touching the database, and a changeset
  failure inside the `Multi` rolls back everything. There is never a partial plan.

  ## The team composes the catalog, it never invents

  The plan JSON accepts `team` (optional, 0-5 items): identifier, name, up to 3 `base` ids
  (entries of `Factory.Catalog`; an empty list means synthesized) and a `project` block, which
  is pure domain text (area files, invariants, the command that proves a criterion; never
  process, commit or persona). Each task may carry `"specialist": "<identifier>"`. The stored
  `prompt` is the body of each base entry, in order, followed by the `project` block. The
  versioning rule (deactivate the active row, insert the new one) is the same as
  `Factory.Team.define/2`, **duplicated here** inside the `Multi` so the whole plan stays
  atomic; the partial unique index (`specialists_active_per_project`) guarantees the
  invariant on both paths.

  ## Phases feed the security audit

  The plan JSON accepts `phases` (optional; absent means none, so old plans keep working): a
  list of `{"version", "title", "milestones": [{"title", "task"}]}` where `task` is the local
  `id` of a task of the SAME plan. Versions must be unique and every `task` must exist, or the
  whole plan is refused. They are written in the same `Ecto.Multi` as the tasks, with the real
  task `code` in each milestone: this is what `Factory.Security.Audit.maybe_enqueue/2` reads
  when a task reaches `done`.

  ## The stack is resolved here, never accepted from the agent blindly (FAB-707.11)

  The JSON accepts `type`, `stack` and `deviation` (`{"criterion", "reason"}`), all optional,
  at the same level as `tasks`: the agent's PROPOSAL. `Factory.Stack.resolve/2` decides,
  reading the original request, and the result (`type`, `stack`, `stack_fixed`) is written to
  the project in the same `Multi` as the tasks. A plan without `type`, or with a type the
  resolver does not know, does NOT fail the planning: it only logs a warning and the project
  keeps `stack: []`.

  The doctrine follows the project's track (`Factory.Tracks.for_domain/1`): `:software` reads
  `priv/doctrine/planner.md`, `:generic` reads `priv/doctrine/generic/planner.md`. The JSON
  format is the same in both; the generic doctrine additionally requires a foundation task and a
  proof `level` on every criterion.

  The JSON `id` is a local integer (1..N) used only to express `dependencies`; the real code
  (`T-NNN`) is assigned here, continuing the project's numbering — like `status` and
  `attempts`, it is a system field.

  `replan/3` is the same exchange in REPLANNING MODE: one task that cannot continue (cycles
  exhausted, or spend above the cap) is split into 2 to 4 substitutes. Same validation, same
  all-or-nothing write; the transaction also cancels the original, points each substitute at it
  (`replanned_from`) and rewires whoever depended on it.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ecto.Multi
  alias Factory.Catalog, as: SpecialistCatalog
  alias Factory.Catalog.Selection
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.Criteria.Allowlist
  alias Factory.Criteria.ProofLevel
  alias Factory.Dispatch, as: PromptDispatch
  alias Factory.Ecosystems
  alias Factory.Index.CodeMap
  alias Factory.InterfaceGate
  alias Factory.Management.Paths
  alias Factory.Planner.CriterionFiles
  alias Factory.Planner.Graph
  alias Factory.Planner.ManagementFiles
  alias Factory.Planner.Unbuildable
  alias Factory.Profile
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Projects.PlanningRun
  alias Factory.Projects.Project
  alias Factory.Projects.Specialist
  alias Factory.Prompt.Prefix
  alias Factory.Provider
  alias Factory.Provider.Request
  alias Factory.Queue.Inheritance
  alias Factory.Queue.Workspace
  alias Factory.Repo
  alias Factory.SimulatedUsers
  alias Factory.Stack
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Dispatch
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Tasks.Usage
  alias Factory.Team.Resolution
  alias Factory.Tools.Catalog
  alias Factory.Tracks

  @role "planner"
  @default_model "sonnet-5"
  @default_max_turns 30
  @min_tasks_new_project 8
  @min_tasks_existing_project 1
  @max_tasks 12
  @max_specialists 5
  @max_base 3
  @replan_min_tasks 2
  @replan_max_tasks 4
  @report_chars 1_500
  @reports_kept 9
  @valid_levels ~w[executed inspected judged]

  # The file of the usage tasks of a phase (FAB-705.4, `Factory.SimulatedUsers`).
  @usage_tasks_file "_management/simulated_users/tasks.json"
  @review_from 8
  # The two rules about who writes a file apply to smaller plans, and to plans of any kind.
  @ownership_from 4

  @doc """
  Plans `request` for `project` (new or existing) by dispatching the `"planner"` role.

  Options: `:model` (default `#{inspect(@default_model)}`), `:max_turns` (default
  #{@default_max_turns}), `:width_review` (default `true`; `false` skips the one extra answer a
  narrow plan of 8+ tasks gets, and the one a plan of #{@ownership_from}+ tasks gets for a file three tasks
  write or a shared file with no single owner, or any plan for a criterion that needs a
  `_management/` file nobody writes (`Factory.Planner.ManagementFiles`) - the canary measures the
  FIRST answer), `:needle` (the `Factory.Provider.Fake` needle, required in tests) and
  `:root` (default `project.path`, passed to the `Factory.Provider.ClaudeCLI` confinement audit).

  The plan has 8 to 12 tasks, **unless `project` already has at least one `done` task** - then
  the range is 1 to 12: a small request on a finished project need not become a big plan. The
  range goes in the MESSAGE sent to the agent, never in the (cached) prefix, because the
  doctrine itself would otherwise make the agent refuse before the validator runs. Such a
  delivered project planned WITHOUT `:require_phase` is maintenance (FAB-407.6): the message also
  carries `<decisions>` and `<map>`, read from `_management/DECISIONS.md` and
  `_management/MAP.md` when they exist.

  Returns `{:ok, %{project: project, tasks: [task, ...]}}` with the tasks persisted and
  preloaded (`:areas`, `:criteria`, `:dependencies`), or `{:error, reason}` having written
  nothing. A project whose conception still awaits approval (`Factory.Conception`) is refused
  with `{:error, {:conception_not_approved, state}}` before the provider is called.
  """
  @spec plan(String.t(), Project.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def plan(request, %Project{} = project, opts \\ []) when is_binary(request) do
    with :ok <- Factory.Conception.ensure_plannable(project) do
      range = task_range(project)
      model = Keyword.get(opts, :model, @default_model)

      opts =
        opts
        |> Keyword.put(:phase, :plan)
        |> Keyword.put(:project_team, project_team(project))
        |> Keyword.put(:first_plan, range == default_range())

      case converse(message(request, range, project, opts), project, opts, range) do
        {:ok, plan, responses} ->
          notify_response(opts, responses)

          request
          |> write_or_record(project, plan, responses, model, opts)
          |> attach_shape(plan)

        {:error, error, responses} ->
          notify_invalid(opts, error, responses)
          record_refused(project, error, responses, model)
          {:error, error}
      end
    end
  end

  # The shape of the graph that was written, and how much of the width review is still open: the
  # caller records both (the state of the roadmap phase) and the log keeps a line.
  defp attach_shape({:ok, written}, %{shape: shape, review: review} = plan) do
    log_shape(plan)
    {:ok, Map.merge(written, %{shape: shape, width_left: review_count(review)})}
  end

  defp attach_shape(failed, _plan), do: failed

  # The one line a measurement reads instead of querying the database: the four numbers of the
  # accepted plan (width, depth, speedup, axis files) and what the review left open.
  defp log_shape(%{shape: shape, review: review}) do
    Logger.info(
      "Planner: graph of #{shape.tasks} task(s), depth #{shape.depth}, width #{shape.width}, " <>
        "speedup #{shape.speedup}, #{length(review.hubs)} axis file(s); " <>
        "#{review_count(review)} width issue(s) left" <>
        if(review.no_screen, do: ", one of them no screen task in an interface phase.", else: ".")
    )
  end

  # A plan that validated can still fail to write: its paid responses are recorded all the same.
  defp write_or_record(request, project, plan, responses, model, opts) do
    case write(stack_context(request, project, opts), project, plan, run_opts(responses, model)) do
      {:error, error} = failed ->
        record_refused(project, error, responses, model)
        failed

      ok ->
        ok
    end
  end

  # What the stack is decided from. A roadmap phase passes `stack_request:` (the user's ORIGINAL
  # request): its own `request` is the roadmap entry plus the map, the decisions and the lessons,
  # where a stray "Node" would fix the stack. A phase plan also never rewrites a stack the project
  # already has. Any other plan decides from its own request, as before.
  defp stack_context(request, project, opts) do
    case Keyword.fetch(opts, :stack_request) do
      {:ok, original} -> %{request: original, defined?: project.stack != []}
      :error -> %{request: request, defined?: false}
    end
  end

  # `on_response: fn raw_text -> ... end` (used by the canary's `--keep`) sees the RAW answer that
  # produced the accepted plan.
  defp notify_response(opts, responses) do
    with fun when is_function(fun, 1) <- Keyword.get(opts, :on_response),
         [_ | _] <- responses do
      fun.(response_text(List.last(responses).blocks))
    end

    :ok
  end

  # `on_invalid: fn raw_text, error -> ... end` (used by the canary) sees the RAW answer of the
  # model that was refused, which `{:error, reason}` alone loses.
  defp notify_invalid(opts, error, responses) do
    with fun when is_function(fun, 2) <- Keyword.get(opts, :on_invalid),
         [_ | _] <- responses do
      fun.(response_text(List.last(responses).blocks), error)
    end

    :ok
  end

  # 1..12 only when THIS project has a `done` task - the sign that there is delivered work.
  # Created, cancelled or blocked tasks prove nothing, and neither does another project's.
  defp task_range(project) do
    if Repo.exists?(from t in Task, where: t.project_id == ^project.id and t.status == :done) do
      @min_tasks_existing_project..@max_tasks
    else
      default_range()
    end
  end

  defp default_range, do: @min_tasks_new_project..@max_tasks

  # The specialists the project already has (R-U53): shown to the planner of a phase plan and
  # citable by its tasks without repeating them in `team`.
  defp project_team(project) do
    Repo.all(
      from s in Specialist,
        where: s.project_id == ^project.id and s.active,
        order_by: s.identifier,
        select: %{identifier: s.identifier, name: s.name, base: s.base}
    )
  end

  @doc """
  REPLANNING MODE: splits `task` (which cannot continue, for `reason`) into 2 to 4 substitutes.

  The planner gets the task, `reason`, the reports of its cycles and the index of the project.
  In ONE transaction the original becomes `cancelled`, the substitutes are written (codes from
  `substitute_code/2`, `replanned_from` pointing at the original, the original's own dependencies on
  the ones that start the chain) and every task that depended on the original is rewired to the
  substitutes. The planner run is recorded against the original (cycle `planner`, dispatch,
  usages), so its cost counts in the task's spend.

  Options as in `plan/3`. Returns `{:ok, %{cancelled: task, tasks: [substitute, ...]}}` or
  `{:error, reason}` having written no task — only the cost of a run that did answer, a plan
  the database refused to write (`{:error, {:write_failed, step, error}}`) included.
  """
  @spec replan(Task.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def replan(%Task{} = task, reason, opts \\ []) when is_binary(reason) do
    task = Repo.preload(task, [:project, :areas, :criteria])
    model = Keyword.get(opts, :model, @default_model)
    opts = opts |> Keyword.put(:phase, :replan) |> Keyword.put(:live_tasks, live_tasks(task))

    range = @replan_min_tasks..@replan_max_tasks

    case converse(with_absent_notice(replan_request(task, reason)), task.project, opts, range) do
      {:ok, plan, responses} ->
        log_shape(plan)

        substitutes =
          plan.tasks |> Enum.map(&Map.put(&1, :specialist, nil)) |> give_orphans(task, opts)

        write_replan(task, substitutes, reason, responses, model)

      {:error, {:provider, _reason} = error, []} ->
        {:error, error}

      {:error, error, responses} ->
        fail_replan(task, error, responses, model)
    end
  end

  # R-Z54: the original's work that no substitute's areas cover would be adopted by every one of
  # them, each falling on a suite that needs the other's half. It goes to the LAST substitute's
  # areas, which then waits for all the others. Not in `:shared` (no branch), not with a single
  # substitute, not without an orphan; and not when the new edges would close a cycle.
  defp give_orphans([_, _ | _] = substitutes, task, opts) do
    claimed = Enum.flat_map(substitutes, & &1.areas)

    orphans =
      if Workspace.isolation(opts) == :worktree,
        do:
          Inheritance.orphans(
            task.project.path,
            task.code,
            Enum.map(task.areas, & &1.path),
            claimed
          ),
        else: []

    {last, others} = List.pop_at(substitutes, -1)
    waits = Enum.uniq(last.dependencies ++ Enum.map(others, & &1.id))
    graph = Map.new(substitutes, &{&1.id, &1.dependencies})

    if orphans == [] or cyclic?(Map.put(graph, last.id, waits)) do
      substitutes
    else
      others ++ [%{last | areas: last.areas ++ orphans, dependencies: waits}]
    end
  end

  defp give_orphans(substitutes, _task, _opts), do: substitutes

  @doc """
  The code of the substitute number `index` (from 0) of the task coded `code`: the WHOLE code of
  the original plus a letter (FAB-407.17). `T-001` gives `T-001a`, `T-001b`...; `T-001a` gives
  `T-001aa`, `T-001ab`... It is unique by induction: `code` is unique in its project, and a task
  is replaced once, since the original becomes `cancelled`, which is terminal.

  ## Examples

      iex> Factory.Planner.substitute_code("T-001", 0)
      "T-001a"
      iex> Factory.Planner.substitute_code("T-001a", 1)
      "T-001ab"
  """
  @spec substitute_code(String.t(), 0..25) :: String.t()
  def substitute_code(code, index) when is_binary(code) and index in 0..25,
    do: code <> <<?a + index>>

  # --- one exchange, with ONE chance to fix refused commands ---------------------------------

  # Asks for the plan and validates it. A plan the validation refuses - whatever the reason -
  # goes back to the planner ONCE, in the same conversation, with the concrete reason (the
  # cycle's path, the unknown id, the count and the range...); a second refusal is an error. If
  # the second call itself fails (provider, quota) the FIRST refusal is the error: it is the
  # plan's fault and the one the caller can act on. Every response that came back is returned,
  # so each one's cost is recorded.
  defp converse(content, project, opts, range) do
    # The tree the plan is checked against (`Factory.Planner.CriterionFiles`).
    opts = Keyword.put_new(opts, :plan_tree, project.path)

    case ask([%{role: :user, content: content}], project, opts) do
      {:error, error} ->
        {:error, error, []}

      {:ok, first} ->
        case parse(first, range, opts) do
          {:ok, plan} -> widen(plan, content, first, project, opts, range)
          {:error, error} -> retry(content, first, error, project, opts, range)
        end
    end
  end

  # A NEW plan of 8+ tasks that comes back narrow goes to the planner ONCE more, with every
  # occurrence and the numbers in one message. So does a plan of ANY kind (new, maintenance,
  # replanning) from 4 tasks up in which three or more tasks write the same file, or a file two
  # or more tasks read has no single owner. Unlike a refusal, whatever the second answer is
  # (even the same, even refused, or no answer at all) the plan is not lost: the first valid
  # plan stands, and what is left open is recorded.
  defp widen(plan, content, first, project, opts, range) do
    review = open_review(plan, opts)

    if review_count(review) + review.no_specialist > 0 do
      messages = [
        %{role: :user, content: content},
        %{role: :assistant, content: response_text(first.blocks)},
        %{role: :user, content: width_message(plan.shape, review)}
      ]

      messages |> ask(project, opts) |> second_answer(plan, first, range, opts)
    else
      {:ok, plan, [first]}
    end
  end

  defp second_answer({:error, _transport}, plan, first, _range, _opts), do: {:ok, plan, [first]}

  defp second_answer({:ok, second}, plan, first, range, opts) do
    case parse(second, range, opts) do
      {:ok, wider} -> {:ok, wider, [first, second]}
      {:error, _refused} -> {:ok, plan, [first, second]}
    end
  end

  # What of the review is asked of THIS plan: everything in a new plan of 8+ tasks, only the
  # ownership of files in any other plan from 4 tasks up (live tasks of the project included,
  # in replanning), nothing below that or with `width_review: false`. A criterion that needs a
  # `_management/` file nobody writes (FAB-407.25), and what no builder can produce (a binary
  # area, an unapproved installer: FAB-305.9), are asked of every plan the review runs on.
  defp open_review(%{shape: shape, review: review}, opts) do
    ownership = %{review | edges: [], chains: [], narrow: false}

    cond do
      not Keyword.get(opts, :width_review, true) ->
        %{
          ownership
          | hubs: [],
            contracts: [],
            management: [],
            unbuildable: [],
            no_screen: false,
            uncited: [],
            no_specialist: 0
        }

      Keyword.get(opts, :phase) == :plan and shape.tasks >= @review_from ->
        review

      review.scope >= @ownership_from ->
        ownership

      true ->
        %{ownership | hubs: [], contracts: []}
    end
  end

  defp width_message(shape, review) do
    [width_note(shape, review), specialist_note(review)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp specialist_note(%{no_specialist: 0}), do: nil

  defp specialist_note(%{no_specialist: count}) do
    "#{count} task(s) of this interface phase write screen files and none of them has a " <>
      "specialist (no specialist on any screen task). The `<specialist-catalog>` and the " <>
      "`<project-team>` (the specialists the project already has) are in the prefix: cite one " <>
      "in `\"specialist\"`, or compose it in `team`. Answer again with the WHOLE plan in a " <>
      "JSON block. If no specialist fits, answer with the same plan."
  end

  defp width_note(shape, review) do
    if review_count(review) > 0, do: width_text(shape, review)
  end

  defp width_text(shape, review) do
    lines =
      Enum.map(review.edges, fn {b, a} ->
        "- task #{b} depends on task #{a}, but task #{b} reads no file task #{a} owns and " <>
          "they share no area. Name the file in `reads`, or drop the dependency."
      end) ++
        Enum.map(review.hubs, fn {path, ids} ->
          "- `#{path}` is an area of tasks #{Enum.join(ids, ", ")}: a file belongs to ONE " <>
            "task. Keep one file per feature, and let the common file only register or " <>
            "import them: a contract task writes it once, for everyone."
        end) ++
        Enum.map(review.contracts, &contract_line/1) ++
        Enum.map(review.management, &management_line/1) ++
        Enum.map(review.unbuildable, &unbuildable_line/1) ++
        if(review.no_screen, do: [no_screen_line(review.surface)], else: []) ++
        Enum.map(review.uncited, &uncited_line/1) ++
        Enum.map(review.chains, fn ids ->
          "- tasks #{Enum.join(ids, " -> ")} form a chain where nobody else waits for each " <>
            "link: merge them into one task, or cut the dependencies."
        end) ++
        if(review.narrow, do: ["- the shape is narrow (see the numbers above)."], else: [])

    Enum.join(width_frame(shape, review, Enum.join(lines, "\n")), "\n\n")
  end

  defp width_frame(
         _shape,
         %{
           edges: [],
           chains: [],
           narrow: false,
           hubs: [],
           contracts: [],
           management: [],
           unbuildable: [],
           no_screen: false
         },
         lines
       ) do
    [
      "The plan is valid, but the client approved a sketch of every screen of this phase " <>
        "(`<screens>`) and the plan leaves some out.",
      lines,
      "Answer again with the WHOLE plan in a JSON block, with every screen the subject of a " <>
        "task. If it genuinely cannot be done, answer with the same plan."
    ]
  end

  defp width_frame(
         _shape,
         %{
           edges: [],
           chains: [],
           narrow: false,
           hubs: [],
           contracts: [],
           management: [],
           unbuildable: []
         },
         lines
       ) do
    [
      "The plan is valid, but the project has `_management/DESIGN.md` and the plan gives it " <>
        "no reader: only the builders of screen tasks get it.",
      lines,
      "Answer again with the WHOLE plan in a JSON block, with the screen code in screen " <>
        "files. If it genuinely cannot be done, answer with the same plan."
    ]
  end

  defp width_frame(
         _shape,
         %{edges: [], chains: [], narrow: false, hubs: [], contracts: [], management: []},
         lines
       ) do
    [
      "The plan is valid, but some tasks ask for what a builder cannot produce: a builder " <>
        "writes text files and runs only the approved commands.",
      lines,
      "Answer again with the WHOLE plan in a JSON block, with those tasks fixed. If it " <>
        "genuinely cannot be done, answer with the same plan."
    ]
  end

  defp width_frame(
         _shape,
         %{edges: [], chains: [], narrow: false, hubs: [], contracts: []},
         lines
       ) do
    [
      "The plan is valid, but some of its criteria can never pass while their task is built: " <>
        "they need a file under `_management/` that is not in the project, which belongs to " <>
        "the factory.",
      lines,
      "Answer again with the WHOLE plan in a JSON block, with those criteria fixed. If it " <>
        "genuinely cannot be done, answer with the same plan."
    ]
  end

  defp width_frame(shape, %{edges: [], chains: [], narrow: false}, lines) do
    [
      "The plan is valid, but its #{shape.tasks} tasks do not agree on who writes each file. " <>
        "Tasks that write the same file can only run one after the other, and a file several " <>
        "tasks read needs ONE task that writes it before them.",
      lines,
      "Answer again with the WHOLE plan in a JSON block, with those files fixed. If it " <>
        "genuinely cannot be done, answer with the same plan."
    ]
  end

  defp width_frame(shape, _review, lines) do
    [
      "The plan is valid but NARROW: #{shape.tasks} tasks, depth #{shape.depth}, " <>
        "width #{shape.width}, speedup #{shape.speedup} (tasks / depth). The build time is " <>
        "the depth of the graph: tasks whose dependencies are done and whose areas do not " <>
        "cross run at the same time.",
      lines,
      "Answer again with the WHOLE plan in a JSON block, wider. If it genuinely cannot be " <>
        "wider, answer with the same plan."
    ]
  end

  defp no_screen_line(surface) do
    "- the phase has an interface and no task of the plan touches a screen file. " <>
      Selection.screen_rule(surface) <> " Put the screen code in such files."
  end

  defp uncited_line(id) do
    "- no task names the screen `#{id}`: name the id and its sketch " <>
      "(`_management/conception/screens/#{id}.html`) in the context of the task that builds it."
  end

  defp management_line(%{task: task, criterion: number, path: path}) do
    "- criterion #{number} of task #{task} needs `#{path}`, which no task writes and the " <>
      "factory only writes later: prove it with an example file inside the areas of task #{task}."
  end

  defp unbuildable_line(%{task: task, path: path}) do
    "- `#{path}` (task #{task}) is a binary file: a builder writes text and runs only the " <>
      "approved commands, it cannot copy it from a template. Leave it out, have the task run " <>
      "the official scaffold that produces it and name that command in the context, or have " <>
      "the task write the script that generates it and name that command in a criterion."
  end

  defp unbuildable_line(%{task: task, phrase: phrase, ecosystem: id}) do
    ecosystem = Ecosystems.by_id(id)

    approved =
      case ecosystem.installers do
        [] -> "none"
        installers -> Enum.map_join(installers, ", ", &"`#{&1}`")
      end

    "- task #{task} names `#{phrase}`, which no builder can run: the approved installers of " <>
      "#{ecosystem.label} are #{approved}. Declare the dependencies in the manifest and " <>
      "lockfile those read, and run the tools through them."
  end

  defp contract_line({path, readers, []}) do
    "- `#{path}` is read by tasks #{Enum.join(readers, ", ")} and no task writes it (it is " <>
      "not in the project either): put it in the areas of ONE task, before the ones that read it."
  end

  defp contract_line({path, readers, owners}) do
    "- `#{path}` is read by tasks #{Enum.join(readers, ", ")} and written by tasks " <>
      "#{Enum.join(owners, ", ")}: a file others read is a contract. ONE task writes it, " <>
      "before the ones that read it."
  end

  # `hubs` and `contracts` look at the plan TOGETHER with the live tasks of the project (given
  # only in replanning), and keep what involves a task of the plan: a file the live tasks
  # already share among themselves is not this plan's to fix.
  defp review(tasks, opts) do
    shape = Graph.shape(tasks)
    ids = Enum.map(tasks, & &1["id"])
    scope = tasks ++ Keyword.get(opts, :live_tasks, [])
    root = Keyword.get(opts, :plan_tree)

    %{
      edges: Graph.unjustified_edges(tasks),
      hubs:
        scope
        |> Graph.hub_files()
        |> Enum.filter(fn {_path, writers} -> any_of?(writers, ids) end),
      contracts:
        scope
        |> Graph.contract_faults()
        |> Enum.filter(fn {_path, readers, owners} -> any_of?(readers ++ owners, ids) end)
        |> Enum.reject(&in_tree?(&1, root)),
      chains: Graph.chains(tasks),
      management: ManagementFiles.unwritten(tasks, scope, root),
      unbuildable: Unbuildable.findings(tasks),
      no_screen: no_screen?(tasks, root, opts),
      uncited: uncited_screens(tasks, opts),
      no_specialist: screen_without_specialist(tasks, opts),
      surface: Keyword.get(opts, :surface, :web),
      narrow: shape.depth > 0.6 * shape.tasks or shape.width < 2,
      scope: length(scope)
    }
  end

  # FAB-707.37: an interface phase (`opts[:interface]`, from `Factory.Conception.Phases`) of a
  # project with `DESIGN.md` whose plan touches no screen file of the project's surface.
  defp no_screen?(tasks, root, opts) do
    surface = Keyword.get(opts, :surface, :web)

    Keyword.get(opts, :interface) == true and is_binary(root) and
      File.regular?(Path.join(root, Paths.design())) and
      not Enum.any?(tasks, fn task ->
        Enum.any?(List.wrap(task["areas"]), &Selection.screen_path?(String.trim(&1), surface))
      end)
  end

  # FAB-707.39: the sketched screens of the phase (`opts[:screens]`, their ids, from
  # `Factory.Conception.Phases`) that no task names in its title, goal or context.
  defp uncited_screens(tasks, opts) do
    text = Enum.map_join(tasks, "\n", &"#{&1["title"]}\n#{&1["goal"]}\n#{&1["context"]}")

    for id <- Keyword.get(opts, :screens, []),
        not Regex.match?(~r/(?<![a-z0-9-])#{Regex.escape(id)}(?![a-z0-9-])/, text),
        do: id
  end

  # R-U53: a NEW plan of an interface phase that writes screen files and gives none of those tasks
  # a specialist. Returns how many tasks write screen files, 0 when it is no fault.
  defp screen_without_specialist(tasks, opts) do
    surface = Keyword.get(opts, :surface, :web)

    screen =
      Enum.filter(tasks, fn task ->
        areas = task["areas"] |> List.wrap() |> Enum.map(&String.trim/1)
        InterfaceGate.screen_paths(areas, surface) != []
      end)

    if Keyword.get(opts, :phase) == :plan and Keyword.get(opts, :interface) == true and
         Enum.all?(screen, &is_nil(&1["specialist"])),
       do: length(screen),
       else: 0
  end

  defp any_of?(found, ids), do: Enum.any?(found, &(&1 in ids))

  # A file nobody in the plan writes is no fault when the project already has it.
  defp in_tree?({_path, _readers, [_ | _]}, _root), do: false
  defp in_tree?({_path, _readers, []}, nil), do: false
  defp in_tree?({path, _readers, []}, root), do: File.exists?(Path.join(root, path))

  defp review_count(review) do
    length(review.edges) + length(review.hubs) + length(review.contracts) +
      length(review.chains) + length(review.management) + length(review.unbuildable) +
      length(review.uncited) +
      if(review.narrow, do: 1, else: 0) +
      if(review.no_screen, do: 1, else: 0)
  end

  # The tasks of the project still to be delivered, other than the one being replanned, in the
  # shape `Factory.Planner.Graph` reads. What a written task reads is the last line of its
  # context (`context_with_reads/2`).
  defp live_tasks(%Task{} = original) do
    from(t in Task,
      where: t.project_id == ^original.project_id and t.id != ^original.id,
      where: t.status not in [:done, :cancelled],
      order_by: t.code,
      preload: [:areas]
    )
    |> Repo.all()
    |> Enum.map(fn task ->
      %{
        "id" => task.code,
        "areas" => Enum.map(task.areas, & &1.path),
        "reads" => written_reads(task.context),
        "dependencies" => []
      }
    end)
  end

  defp written_reads(nil), do: []

  defp written_reads(context) do
    case Regex.run(~r/(?:\A|\n)Reads: ([^\n]+)\s*\z/, context) do
      [_, files] -> String.split(files, ", ", trim: true)
      nil -> []
    end
  end

  defp retry(content, first, error, project, opts, range) do
    messages = [
      %{role: :user, content: content},
      %{role: :assistant, content: response_text(first.blocks)},
      %{role: :user, content: refusal_message(error, range)}
    ]

    case ask(messages, project, opts) do
      {:error, _transport} ->
        {:error, error, [first]}

      {:ok, second} ->
        case parse(second, range, opts) do
          {:ok, plan} -> {:ok, plan, [first, second]}
          {:error, error} -> {:error, error, [first, second]}
        end
    end
  end

  defp parse(response, range, opts) do
    with {:ok, raw} <- extract_json(response.blocks) do
      validate_plan(raw, range, opts)
    end
  end

  defp refusal_message({:criteria_refused, _refusals} = error, range) do
    "The plan was NOT written: #{describe(error, range)}\n\n" <>
      "Answer again with the WHOLE plan in a JSON block, with only those criteria fixed."
  end

  defp refusal_message({:several, errors}, range) do
    reasons =
      errors
      |> Enum.with_index(1)
      |> Enum.map_join("\n\n", fn {error, n} -> "#{n}. #{describe(error, range)}" end)

    "The plan was NOT written, for #{length(errors)} reasons:\n\n#{reasons}\n\n" <>
      "Answer again with the WHOLE plan in a JSON block, fixing only those."
  end

  defp refusal_message(error, range) do
    "The plan was NOT written: #{describe(error, range)}\n\n" <>
      "Answer again with the WHOLE plan in a JSON block, fixing only that."
  end

  # The concrete reason a plan was refused, in the words the planner is told.
  defp describe({:criteria_refused, refusals}, _range) do
    lines =
      Enum.map_join(refusals, "\n", fn refusal ->
        "- task #{refusal.task}, criterion \"#{refusal.criterion}\": `#{refusal.command}` " <>
          "refused (#{refusal.reason})"
      end)

    "these criterion commands are refused by the allowlist " <>
      "(a command is ONE simple command - no `;`, `&&`, `|`, redirection, `$`, inline " <>
      "script such as `python -c`, or quotes (the command is split on spaces and quotes " <>
      "are never removed); to check more, write a test and use the runner's command):\n\n" <>
      lines <> absent_line(refusals) <> accepted_programs(refusals)
  end

  defp describe({:task_count_out_of_range, count}, range),
    do: "the plan has #{count} task(s) and the accepted range is #{range.first} to #{range.last}."

  defp describe({:dependency_cycle, path}, _range),
    do:
      "the dependencies form a cycle: #{Enum.join(path, " -> ")}. " <>
        "Remove one of these dependencies."

  defp describe({:unknown_dependency, task, dependency}, _range),
    do: "task #{task} depends on #{inspect(dependency)}, which is not the id of any task."

  defp describe({:duplicate_id, ids}, _range),
    do: "task id(s) used more than once: #{Enum.join(Enum.uniq(ids), ", ")}."

  defp describe({:incomplete_task, id, what}, _range),
    do: "task #{inspect(id)} is incomplete: it #{what}."

  defp describe({:directory_area, id, area}, _range),
    do:
      "task #{id} lists the area #{inspect(area)}, which is a directory. " <>
        "An area is ONE file path, never a directory."

  defp describe({:executed_without_command, id, text}, _range),
    do:
      "task #{id}: the criterion #{inspect(text)} has level \"executed\" but no `command`. " <>
        "Give it the command that proves it, or change its level."

  defp describe({:judged_without_rubric, id}, _range),
    do:
      "task #{id} has a `judged` criterion but its `context` has no `## Rubric` section " <>
        "(a list of `- item` lines to judge against)."

  defp describe({:response_without_json, _text}, _range),
    do: "your last message has no JSON object with a `tasks` list."

  defp describe({:invalid_json, reason}, _range),
    do: "the JSON block does not parse (#{String.slice(inspect(reason), 0, 200)})."

  defp describe({:invalid_plan, why}, _range), do: "the plan is invalid: #{inspect(why)}."

  defp describe({:team_too_large, count}, _range),
    do: "the team has #{count} specialists; the maximum is #{@max_specialists}."

  defp describe(:incomplete_specialist, _range),
    do:
      "a specialist of the team lacks an identifier, a name, a `project` text or a valid `base`."

  defp describe(:duplicate_identifier, _range),
    do: "two specialists of the team share an identifier."

  defp describe({:unknown_base, ids}, _range),
    do: "`base` ids that are not in the specialist catalog: #{Enum.join(ids, ", ")}."

  defp describe({:unknown_specialist, id}, _range),
    do: "a task names the specialist #{inspect(id)}, which is not in `team`."

  defp describe({:shared_without_path, a, b, path}, _range),
    do:
      "tasks #{a} and #{b} both list the area #{inspect(path)} and neither depends on the " <>
        "other (directly or not): their order would be left to chance. Make one depend on " <>
        "the other, or give the file to ONE task."

  defp describe({:criterion_files_not_owned, refusals}, _range) do
    lines =
      Enum.map_join(refusals, "
", fn refusal ->
        "- task #{refusal.task}, criterion \"#{refusal.criterion}\": `#{refusal.file}` " <>
          file_owner(refusal)
      end)

    "these criteria run a file that does not exist yet and that neither their task nor any " <>
      "task it depends on creates (a builder writes only its own `areas`, so the criterion " <>
      "would fail until a later task runs):
#{lines}
Put the file in the `areas` of the " <>
      "task (or of one it depends on), or move the criterion to the task that creates it."
  end

  defp describe({:installed_area, owned}, _range) do
    Enum.map_join(owned, "
", fn %{task: task, path: path} ->
      "task #{task}: the factory installs `#{path}` and writes it again before every replay: " <>
        "no task owns it. What the driver cannot do is not fixed in the project: write the " <>
        "entry with the actions the driver knows, or leave the task blocked with that reason."
    end)
  end

  defp describe({:foundation_without_ci, roots}, _range),
    do:
      "this is the project's first plan and no task has `_management/ci.json` in its `areas`: " <>
        "the foundation (the first task, with no dependency; candidates: " <>
        "#{Enum.join(roots, ", ")}) declares it, with a `tests` stage that runs the command " <>
        "checking the whole project (the test runner, or the artifact's checker) and a `setup` " <>
        "stage when the project installs anything."

  defp describe({:reads_cycle, path}, _range),
    do:
      "a task reads a file another task owns, which makes it depend on that task, and that " <>
        "closes a cycle: #{Enum.join(path, " -> ")}. Fix `reads` or drop a dependency."

  defp describe(:incomplete_phase, _range),
    do: "a phase lacks a string `version`, or one of its milestones lacks a `title` or a `task`."

  defp describe(:duplicate_phase_version, _range), do: "two phases share a `version`."

  defp describe({:phase_not_declared, id}, _range),
    do:
      "the `phases` list must declare exactly ONE entry with \"version\": #{inspect(id)} " <>
        "and at least one milestone (`title` and `task`); without it the phase can never close."

  defp describe({:unknown_milestone_task, id}, _range),
    do: "a milestone cites the task #{inspect(id)}, which is not in this plan."

  defp describe({:usage_tasks_invalid, version, reason}, _range),
    do:
      "phase #{version} has a screen and its usage script is replayed: " <>
        usage_reason(version, reason) <>
        " ONE task has `#{@usage_tasks_file}` in its `areas`, reads the screens it names " <>
        "(`reads` or `dependencies`), is cited by a milestone of phase #{version} and has 3 " <>
        "to 5 executed criteria, one per entry, each command exactly " <>
        "`#{SimulatedUsers.replay_command("#{version}-U<n>")}` (a terminal program: " <>
        "`#{SimulatedUsers.replay_command("#{version}-U<n>", :terminal)}`)."

  defp describe(other, _range), do: inspect(other)

  defp absent_line(refusals) do
    if Enum.any?(refusals, &(&1.reason == :not_on_this_machine)),
      do: "\n\n" <> absent_notice(Allowlist.absent()),
      else: ""
  end

  # The programs of `Allowlist.machine_only/0` this machine lacks, said in the request and in the
  # refusal: the same words, so the planner reads the fix before it errs (FAB-407.10).
  defp absent_notice(absent) do
    Enum.map_join(absent, ", ", &"`#{&1}`") <>
      " are not installed on the machine that runs the criteria: a criterion that runs them " <>
      "is refused. Check a file's content in a test in the task's test file, run with the " <>
      "runner's command (`node --test test/x.test.mjs`)."
  end

  defp with_absent_notice(text) do
    case Allowlist.absent() do
      [] -> text
      absent -> String.trim_trailing(text) <> "\n\n" <> absent_notice(absent)
    end
  end

  defp accepted_programs(refusals) do
    if Enum.any?(refusals, &(&1.reason in [:binary_not_allowed, :not_on_this_machine])),
      do:
        "\n\nThe accepted programs are " <>
          Enum.map_join(Allowlist.binaries() -- Allowlist.absent(), ", ", &"`#{&1}`") <>
          ". `npx` is never accepted: call the tool the project installs by its own name " <>
          "(`jest --ci __tests__/x.test.ts`) or through a project script.",
      else: ""
  end

  defp file_owner(%{owner: nil}), do: "is in the `areas` of no task."

  defp file_owner(%{owner: owner, task: task}),
    do: "is an area of task #{owner}, which does not come before task #{task}."

  defp usage_reason(_version, :missing),
    do: "no task has `#{@usage_tasks_file}` in its `areas`."

  defp usage_reason(_version, :several),
    do: "more than one task has `#{@usage_tasks_file}` in its `areas`."

  defp usage_reason(_version, {:count, n}),
    do: "the usage task has #{n} replay criteria; it needs 3 to 5."

  defp usage_reason(_version, {:duplicate_id, id}),
    do: "the usage task replays #{inspect(id)} more than once."

  defp usage_reason(version, {:id, id}),
    do: "the replay id #{inspect(id)} does not start with \"#{version}-\"."

  defp usage_reason(_version, :reads_nothing),
    do: "the usage task has no `reads` and no `dependencies`: it would name the screens unseen."

  defp usage_reason(version, :not_a_milestone),
    do: "no milestone of phase #{version} cites the usage task."

  defp usage_reason(version, {:driver, id, driver}),
    do:
      "the replay of #{inspect(id)} is not the #{driver} driver's, the one this phase's " <>
        "program runs in: its command is exactly " <>
        "`#{SimulatedUsers.replay_command("#{version}-U<n>", driver)}`. The real-window " <>
        "replay (`window.py`) only runs at the milestone, never in a task."

  @refusal_atoms [:incomplete_specialist, :duplicate_identifier, :incomplete_phase] ++
                   [:duplicate_phase_version]
  @refusal_tags [
    :task_count_out_of_range,
    :dependency_cycle,
    :unknown_dependency,
    :duplicate_id,
    :incomplete_task,
    :directory_area,
    :executed_without_command,
    :judged_without_rubric,
    :response_without_json,
    :invalid_json,
    :invalid_plan,
    :team_too_large,
    :unknown_base,
    :unknown_specialist,
    :unknown_milestone_task,
    :criteria_refused,
    :several,
    :shared_without_path,
    :criterion_files_not_owned,
    :reads_cycle,
    :installed_area,
    :foundation_without_ci,
    :phase_not_declared,
    :usage_tasks_invalid
  ]

  @doc """
  Whether `error` is the plan itself being refused (deterministic: asking again, cold, would
  refuse it again) as opposed to the provider, the quota or the database failing.
  """
  @spec refusal?(term()) :: boolean()
  def refusal?(error) when is_atom(error), do: error in @refusal_atoms

  def refusal?(error) when is_tuple(error) and tuple_size(error) > 0,
    do: elem(error, 0) in @refusal_tags

  def refusal?(_other), do: false

  # --- what a refused plan cost ----------------------------------------------------------------

  # The paid responses of a run that produced no plan (FAB-407.12). A written plan hangs its
  # cost on its first task; a refused one has no task, so it is kept per project and
  # `Autopilot.History.planning_spent/1` adds it to the ceiling. Nothing to record when the
  # provider never answered.
  defp record_refused(_project, _error, [], _model), do: :ok

  defp record_refused(project, error, responses, model) do
    cost =
      responses
      |> run_opts(model)
      |> Keyword.fetch!(:usages)
      |> Enum.reduce(Decimal.new(0), &Decimal.add(&2, &1.cost_usd))

    _ =
      %PlanningRun{}
      |> PlanningRun.changeset(%{
        project_id: project.id,
        reason: String.slice(inspect(error), 0, 2_000),
        model: model,
        responses: length(responses),
        cost_usd: cost
      })
      |> Repo.insert()

    :ok
  end

  # --- the provider exchange -------------------------------------------------------------

  defp ask(messages, project, opts) do
    model = Keyword.get(opts, :model, @default_model)

    provider_request = %Request{
      model: model,
      role: @role,
      prefix: prefix(project, model, opts),
      messages: messages,
      tools: role_tools(),
      max_turns: Keyword.get(opts, :max_turns, @default_max_turns)
    }

    provider_opts =
      opts
      |> Keyword.take([:needle, :root])
      |> Keyword.put_new(:root, project.path)

    case Provider.chat(provider_request, provider_opts) do
      {:ok, response} ->
        {:ok, response}

      {:error, {:with_usage, reason, usage}} ->
        record_failed_call(project, reason, model, usage)
        {:error, {:provider, reason}}

      {:error, reason} ->
        {:error, {:provider, reason}}
    end
  end

  # FAB-407.12: a call that failed after being paid has no response to hang its cost on.
  defp record_failed_call(project, reason, model, usage) do
    {:ok, record} = CostUsage.to_record(model, usage, dispatch_id: 0, turn: 1)

    _ =
      %PlanningRun{}
      |> PlanningRun.changeset(%{
        project_id: project.id,
        reason: String.slice(inspect(reason), 0, 2_000),
        model: model,
        responses: 1,
        cost_usd: record.cost_usd
      })
      |> Repo.insert()

    :ok
  end

  defp role_tools do
    case Catalog.for_role(@role) do
      {:ok, tools} -> Map.keys(tools)
      {:error, _reason} -> []
    end
  end

  # The planner works on no existing task, so the doctrine is built here: generic role, no
  # specialist, index of the TARGET project. The request itself goes as a message, not in the
  # prefix, since it changes on every call.
  #
  # The `role-planner` catalog entries (conception, personas, requirements) go in a
  # `<knowledge>` block at the end of the doctrine band: same bytes on every call, so the cache
  # reads it. `opts[:entries]`: `:none` injects nothing, a list of ids injects exactly those.
  defp prefix(project, model, opts) do
    doctrine =
      :planner
      |> Resolution.resolve(nil, [])
      |> Resolution.doctrine(doctrine_text(Tracks.for_domain(project.domain)))
      |> Kernel.<>("\n\n" <> catalog_block())
      |> append_project_team(opts)
      |> append_knowledge(opts)
      |> append_design(project)

    index =
      [root: project.path]
      |> CodeMap.extract()
      |> CodeMap.render(root: project.path, budget: CodeMap.default_budget())

    model
    |> Prefix.build(tools: role_tools(), doctrine: doctrine, index: index)
    |> Map.fetch!(:blocks)
    |> Enum.map(&provider_block/1)
  end

  # What the project already has, by code (R-U53): a phase plan may cite these identifiers.
  defp append_project_team(doctrine, opts) do
    case Keyword.get(opts, :project_team, []) do
      [] ->
        doctrine

      team ->
        lines = Enum.map(team, &"- `#{&1.identifier}`: #{&1.name}#{team_base(&1.base)}")
        doctrine <> "\n\n<project-team>\n" <> Enum.join(lines, "\n") <> "\n</project-team>"
    end
  end

  defp team_base(nil), do: ""
  defp team_base(base), do: " (base: #{base})"

  defp append_knowledge(doctrine, opts) do
    catalog_opts = Keyword.take(opts, [:directory])
    role_opts = Keyword.take(opts, [:directory, :phase, :planner_entries])

    ids =
      case Keyword.get(opts, :entries, :default) do
        :none -> []
        ids when is_list(ids) -> ids
        :default -> Selection.for_role(:planner, role_opts)
      end

    case PromptDispatch.knowledge_block(ids, catalog_opts) do
      nil -> doctrine
      block -> doctrine <> "

" <> block
    end
  end

  # The project's design contract (FAB-707.28), whenever `_management/DESIGN.md` exists: the
  # same `<design>` bytes the builders of the screen tasks get, last in the doctrine band.
  defp append_design(doctrine, project) do
    case PromptDispatch.design_block(project.path) do
      nil -> doctrine
      block -> doctrine <> "\n\n" <> block
    end
  end

  defp provider_block(%Factory.Prompt.Block{text: text, cache_breakpoint: cache_breakpoint}) do
    %Factory.Provider.Block{text: text, cache_breakpoint: cache_breakpoint}
  end

  defp doctrine_text(:software), do: read_doctrine("doctrine/planner.md")
  defp doctrine_text(:generic), do: read_doctrine("doctrine/generic/planner.md")

  defp read_doctrine(relative_path) do
    :factory
    |> Application.app_dir("priv")
    |> Path.join(relative_path)
    |> File.read!()
  end

  # The catalog index is ASSEMBLED HERE, by code, never pasted by hand into the doctrine
  # (entries change and nobody remembers to update two copies). "specialists/INDEX.md" is the
  # same file `Factory.Catalog` reads; byte-for-byte stable between dispatches, so it joins
  # the `:doctrine` band, which carries a cache breakpoint.
  defp catalog_block do
    text = read_doctrine("specialists/INDEX.md")
    "<specialist-catalog>\n#{String.trim(text)}\n</specialist-catalog>"
  end

  # --- extract the JSON from the last message ---------------------------------------------

  defp response_text(blocks) do
    blocks
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", &(&1[:text] || ""))
  end

  defp extract_json(blocks) do
    text = response_text(blocks)

    # `JsonAnswer` first (balanced braces, fences and braces inside strings ignored); the fence
    # regex stays only for what it can still say: the block that does not decode, and why.
    case Factory.JsonAnswer.decode(text, "tasks") do
      {:ok, map} -> {:ok, map}
      {:error, :not_json} -> extract_fenced(text)
    end
  end

  defp extract_fenced(text) do
    case last_json_block(text) do
      nil ->
        {:error, {:response_without_json, text}}

      body ->
        case Jason.decode(body) do
          {:ok, map} -> {:ok, map}
          {:error, reason} -> {:error, {:invalid_json, reason}}
        end
    end
  end

  # The LAST fenced block that is the plan (a JSON object with "tasks"): the end of the
  # conversation decides, never an earlier excerpt. A closing example block after the plan
  # (```bash, ```text) must not hide it; with no such block, the last block is the one reported.
  # Tolerates CRLF and a fence closed without a preceding newline.
  defp last_json_block(text) do
    blocks =
      ~r/```[a-zA-Z]*[ \t]*\r?\n(.*?)\s*```/s
      |> Regex.scan(text)
      |> Enum.map(fn [_, body] -> body end)

    Enum.find(Enum.reverse(blocks), &plan_json?/1) || List.last(blocks)
  end

  defp plan_json?(body), do: match?({:ok, %{"tasks" => _}}, Jason.decode(body))

  # The range goes in the message, never in the cached prefix. The default range needs no
  # notice: the doctrine already covers it and the request goes untouched. A delivered project
  # (the 1..12 range) that is not planning a roadmap phase is MAINTENANCE: the message also
  # carries its decisions and its map (FAB-407.6) - a phase plan already gets them in its own
  # request (`Factory.Conception.Phases`).
  defp message(request, range, project, opts) do
    with_absent_notice(range_message(request, range, project, opts))
  end

  defp range_message(request, range, project, opts) do
    if range == default_range() do
      request
    else
      [
        request,
        "(This project already has a finished task: the plan accepts #{range.first} to " <>
          "#{range.last} tasks - deliver only what the request asks for, without padding to " <>
          "reach a number.)"
        | maintenance_context(project, opts)
      ]
      |> Enum.join("

")
    end
  end

  defp maintenance_context(project, opts) do
    if Keyword.has_key?(opts, :require_phase) do
      []
    else
      for {tag, relative} <- [decisions: Paths.decisions(), map: Paths.map()],
          {:ok, text} <- [File.read(Path.join(project.path, relative))],
          String.trim(text) != "",
          do: "<#{tag}>
#{String.trim(text)}
</#{tag}>"
    end
  end

  # --- validate the plan before touching the database --------------------------------------

  defp validate_plan(%{"tasks" => tasks} = raw, range, opts) when is_list(tasks) do
    team = Map.get(raw, "team", [])
    phases = Map.get(raw, "phases", [])

    cond do
      length(tasks) not in range ->
        {:error, {:task_count_out_of_range, length(tasks)}}

      (reason = validate_tasks(tasks)) != :ok ->
        reason

      (reason = validate_dependencies(tasks)) != :ok ->
        reason

      (reason = validate_team(team)) != :ok ->
        reason

      (reason = validate_task_specialists(tasks, team, opts)) != :ok ->
        reason

      true ->
        finish_plan(raw, tasks, team, phases, opts)
    end
  end

  defp validate_plan(_other, _range, _opts), do: {:error, {:invalid_plan, :tasks_field_missing}}

  # The phases, the criterion commands and the structure are ALL checked, so the one answer the
  # planner gets back carries every refusal they see (FAB-407.12): one error goes back as it
  # always did, two to four as `{:several, errors}`, in this order (the fourth: a task owning a
  # file the factory installs, R-U41). The plan is assembled only
  # with none.
  defp finish_plan(raw, tasks, team, phases, opts) do
    criteria =
      case refused_commands(tasks) do
        [] -> :ok
        refusals -> {:error, {:criteria_refused, refusals}}
      end

    installed =
      case ManagementFiles.owned_installed(tasks) do
        [] -> :ok
        owned -> {:error, {:installed_area, owned}}
      end

    structure = plan_structure(tasks, opts)

    checks = [
      validate_phase_plan(phases, tasks, opts),
      criteria,
      structure,
      installed,
      foundation_ci(tasks, opts)
    ]

    case for({:error, error} <- checks, do: error) do
      [] ->
        {:ok, tasks} = structure

        {:ok,
         %{
           tasks: normalize(tasks),
           team: normalize_team(team),
           phases: normalize_phases(phases),
           stack_proposal: stack_proposal(raw),
           shape: Graph.shape(tasks),
           review: review(tasks, opts)
         }}

      [error] ->
        {:error, error}

      errors ->
        {:error, {:several, errors}}
    end
  end

  # The first plan of a new project (no `done` task, not a replan) on a tree without
  # `_management/ci.json` must have a task that writes it: nothing else declares the command
  # that checks the whole project.
  defp foundation_ci(tasks, opts) do
    root = Keyword.get(opts, :plan_tree)
    ci = Paths.ci()

    with true <- Keyword.get(opts, :first_plan, false),
         true <- is_binary(root) and not File.exists?(Path.join(root, ci)),
         false <- Enum.any?(tasks, &(ci in List.wrap(&1["areas"]))) do
      roots = for t <- tasks, List.wrap(t["dependencies"]) == [], do: t["id"]
      {:error, {:foundation_without_ci, roots}}
    else
      _ok -> :ok
    end
  end

  # What a task reads and does not own is a dependency (the missing ones are added here; one
  # that closes a cycle is refused). Two tasks on the same file with no order are refused, and so
  # is a criterion that runs a file only a task after it creates (R-A9). The first that fails is
  # the error.
  defp plan_structure(tasks, opts) do
    with {:ok, tasks} <- add_missing_edges(tasks, Keyword.get(opts, :plan_tree)),
         :ok <- no_shared_without_path(tasks),
         :ok <- criterion_files_owned(tasks, Keyword.get(opts, :plan_tree)) do
      {:ok, tasks}
    end
  end

  # The edges to the foundation (FAB-407.13) come after the read ones, so a task that reaches it
  # through a read gets no redundant edge. They close no cycle: the foundation depends on nobody.
  defp add_missing_edges(tasks, root) do
    tasks = add_edges(tasks, Graph.missing_edges(tasks, root))
    tasks = add_edges(tasks, Graph.foundation_edges(tasks, root))
    graph = Map.new(tasks, &{&1["id"], &1["dependencies"]})

    case cycle_path(graph) do
      nil -> {:ok, tasks}
      path -> {:error, {:reads_cycle, path}}
    end
  end

  defp add_edges(tasks, edges) do
    added = Enum.group_by(edges, &elem(&1, 0), &elem(&1, 1))

    Enum.map(tasks, fn task ->
      extra = Map.get(added, task["id"], [])
      Map.put(task, "dependencies", Enum.uniq(List.wrap(task["dependencies"]) ++ extra))
    end)
  end

  defp criterion_files_owned(tasks, root) do
    case CriterionFiles.unowned(tasks, root) do
      [] -> :ok
      refusals -> {:error, {:criterion_files_not_owned, refusals}}
    end
  end

  defp no_shared_without_path(tasks) do
    case Graph.shared_without_path(tasks) do
      [] -> :ok
      [{a, b, path} | _] -> {:error, {:shared_without_path, a, b, path}}
    end
  end

  defp validate_tasks(tasks) do
    ids = Enum.map(tasks, & &1["id"])

    cond do
      (task = Enum.find(tasks, &invalid_task?/1)) != nil -> task_fault(task)
      Enum.uniq(ids) != ids -> {:error, {:duplicate_id, ids -- Enum.uniq(ids)}}
      (fault = Enum.find_value(tasks, &judged_without_rubric/1)) != nil -> fault
      true -> :ok
    end
  end

  # WHY a task is invalid, as concretely as the plan allows: the reason goes back to the planner.
  defp task_fault(task) do
    id = task["id"]
    required = fn value, what -> if value in [nil, []], do: incomplete(id, what) end

    Enum.find_value(
      [
        fn ->
          if blank?(id) or blank?(task["title"]) or blank?(task["goal"]),
            do: incomplete(id, "an id, a title and a goal")
        end,
        fn -> required.(valid_list(task["areas"]), "at least one area (a file path)") end,
        fn -> directory_fault(id, task["areas"]) end,
        fn -> reads_fault(id, task["reads"]) end,
        fn -> required.(valid_list(task["criteria"]), "at least one criterion") end,
        fn -> criterion_fault(task) end
      ],
      & &1.()
    )
  end

  defp reads_fault(id, reads) do
    unless valid_reads?(reads),
      do: incomplete(id, "`reads` to be a list of file paths, never directories")
  end

  defp valid_reads?(nil), do: true
  defp valid_reads?(reads) when is_list(reads), do: Enum.all?(reads, &valid_area?/1)
  defp valid_reads?(_reads), do: false

  defp valid_list(list) when is_list(list), do: list
  defp valid_list(_other), do: nil

  defp incomplete(id, what), do: {:error, {:incomplete_task, id, "needs " <> what}}

  defp directory_fault(id, areas) do
    if directory = directory_area(areas), do: {:error, {:directory_area, id, directory}}
  end

  defp criterion_fault(%{"id" => id, "criteria" => criteria}) do
    case Enum.find(criteria, &executed_without_command?/1) do
      nil ->
        {:error,
         {:incomplete_task, id,
          "every criterion needs a text and a level of #{Enum.join(@valid_levels, ", ")}"}}

      criterion ->
        {:error, {:executed_without_command, id, criterion_text(criterion)}}
    end
  end

  defp criterion_text(%{"text" => text}) when is_binary(text), do: String.trim(text)
  defp criterion_text(_criterion), do: ""

  defp executed_without_command?(%{"level" => "executed"} = criterion),
    do: command_or_nil(criterion["command"]) == nil

  defp executed_without_command?(_criterion), do: false

  # A `judged` criterion is closed against the task's `## Rubric` (the gate refuses it
  # otherwise): the plan that cannot be closed is refused while the planner can still fix it.
  defp judged_without_rubric(task) do
    judged? =
      Enum.any?(
        task["criteria"],
        &(&1["level"] == "judged" and command_or_nil(&1["command"]) == nil)
      )

    if judged? and ProofLevel.rubric(task["context"]) == [] do
      {:error, {:judged_without_rubric, task["id"]}}
    end
  end

  defp invalid_task?(task) do
    blank?(task["id"]) or blank?(task["title"]) or blank?(task["goal"]) or
      not valid_areas?(task["areas"]) or not valid_criteria?(task["criteria"]) or
      not valid_reads?(task["reads"])
  end

  defp blank?(nil), do: true
  defp blank?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank?(_value), do: false

  defp valid_areas?(areas) when is_list(areas) and areas != [],
    do: Enum.all?(areas, &valid_area?/1)

  defp valid_areas?(_areas), do: false

  # Never a directory: refuse anything ending in a path separator. The area is trimmed FIRST,
  # because that is what gets stored: `"lib/x/ "` is the directory `lib/x/`.
  defp valid_area?(area) do
    is_binary(area) and String.trim(area) != "" and not directory?(area)
  end

  defp directory?(area) do
    area = String.trim(area)
    String.ends_with?(area, "/") or String.ends_with?(area, "\\")
  end

  defp directory_area(areas), do: Enum.find(areas, &(is_binary(&1) and directory?(&1)))

  defp valid_criteria?(criteria) when is_list(criteria) and criteria != [],
    do: Enum.all?(criteria, &valid_criterion?/1)

  defp valid_criteria?(_criteria), do: false

  defp valid_criterion?(%{"text" => text} = criterion) do
    not blank?(text) and valid_level?(criterion["level"]) and
      not executed_without_command?(criterion)
  end

  defp valid_criterion?(_criterion), do: false

  # The SAME sensor the verifier uses (`Allowlist.check/1`), plus the program this machine lacks
  # (`check_here/2`): a command that would fail at verification time is refused here, while the
  # planner can still fix it.
  # `inspected`/`judged` criteria carry no command and never reach the allowlist.
  defp refused_commands(tasks) do
    absent = Allowlist.absent()

    for task <- tasks,
        criterion <- task["criteria"],
        command = command_or_nil(criterion["command"]),
        {:refused, reason} <- [Allowlist.check_here(command, absent)] do
      %{
        task: task["id"],
        criterion: String.trim(criterion["text"]),
        command: command,
        reason: reason
      }
    end
  end

  defp valid_level?(nil), do: true
  defp valid_level?(level), do: level in @valid_levels

  defp validate_dependencies(tasks) do
    ids = MapSet.new(tasks, & &1["id"])
    graph = Map.new(tasks, &{&1["id"], List.wrap(&1["dependencies"])})

    with nil <- unknown_dependency(graph, ids),
         nil <- cycle_path(graph) do
      :ok
    else
      {task, dependency} -> {:error, {:unknown_dependency, task, dependency}}
      path -> {:error, {:dependency_cycle, path}}
    end
  end

  defp unknown_dependency(graph, ids) do
    Enum.find_value(graph, fn {id, deps} ->
      if dependency = Enum.find(deps, &(&1 not in ids)), do: {id, dependency}
    end)
  end

  @doc false
  @spec cyclic?(%{term() => [term()]}) :: boolean()
  def cyclic?(graph), do: cycle_path(graph) != nil

  # The first cycle found, as the nodes along it (`[1, 2, 1]`), or `nil`. Depth-first: meeting a
  # node that is on the current path again IS the cycle; `done` holds the nodes from which no
  # cycle is reachable.
  defp cycle_path(graph) do
    graph
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce_while(MapSet.new(), fn node, done ->
      case walk(graph, node, [], done) do
        {:cycle, path} -> {:halt, {:cycle, path}}
        {:ok, done} -> {:cont, done}
      end
    end)
    |> case do
      {:cycle, path} -> path
      _no_cycle -> nil
    end
  end

  # `path` is the way down to `node`, nearest first.
  defp walk(graph, node, path, done) do
    cond do
      node in path ->
        around = Enum.take_while(path, &(&1 != node)) ++ [node]
        {:cycle, Enum.reverse(around) ++ [node]}

      MapSet.member?(done, node) ->
        {:ok, done}

      true ->
        case walk_dependencies(graph, node, path, done) do
          {:ok, done} -> {:ok, MapSet.put(done, node)}
          cycle -> cycle
        end
    end
  end

  defp walk_dependencies(graph, node, path, done) do
    graph
    |> Map.get(node, [])
    |> Enum.reduce_while({:ok, done}, fn dependency, {:ok, done} ->
      case walk(graph, dependency, [node | path], done) do
        {:cycle, _path} = cycle -> {:halt, cycle}
        {:ok, done} -> {:cont, {:ok, done}}
      end
    end)
  end

  # --- team: validate BEFORE touching the database, like cycles and directory areas ----------

  defp validate_team(team) when is_list(team) do
    identifiers = Enum.map(team, & &1["identifier"])

    cond do
      length(team) > @max_specialists ->
        {:error, {:team_too_large, length(team)}}

      Enum.any?(team, &invalid_specialist?/1) ->
        {:error, :incomplete_specialist}

      Enum.uniq(identifiers) != identifiers ->
        {:error, :duplicate_identifier}

      (reason = validate_bases(team)) != :ok ->
        reason

      true ->
        :ok
    end
  end

  defp validate_team(_team), do: {:error, {:invalid_plan, :invalid_team}}

  defp invalid_specialist?(specialist) do
    blank?(specialist["identifier"]) or blank?(specialist["name"]) or
      blank?(specialist["project"]) or not valid_base?(specialist["base"])
  end

  defp valid_base?(nil), do: true

  defp valid_base?(base) when is_list(base) do
    length(base) <= @max_base and Enum.all?(base, &(is_binary(&1) and &1 != ""))
  end

  defp valid_base?(_base), do: false

  # Every `base` id, of every `team` entry, must exist in the curated catalog, never an id
  # invented by the agent.
  defp validate_bases(team) do
    team
    |> Enum.flat_map(&List.wrap(&1["base"]))
    |> Enum.uniq()
    |> Enum.reject(&SpecialistCatalog.get(&1))
    |> case do
      [] -> :ok
      unknown -> {:error, {:unknown_base, unknown}}
    end
  end

  # Every task that references a "specialist" must reference an identifier present in `team` or an
  # active specialist of the project (`opts[:project_team]`, R-U53).
  defp validate_task_specialists(tasks, team, opts) do
    identifiers =
      MapSet.union(
        MapSet.new(team, & &1["identifier"]),
        MapSet.new(Keyword.get(opts, :project_team, []), & &1.identifier)
      )

    tasks
    |> Enum.map(& &1["specialist"])
    |> Enum.reject(&(is_nil(&1) or &1 in identifiers))
    |> case do
      [] -> :ok
      [first | _] -> {:error, {:unknown_specialist, first}}
    end
  end

  # --- phases: versions unique, every milestone cites a task of this very plan ------------------

  defp validate_phases(phases, tasks, required) when is_list(phases) do
    ids = MapSet.new(tasks, & &1["id"])
    versions = Enum.map(phases, &(is_map(&1) && &1["version"]))

    cond do
      Enum.any?(phases, &invalid_phase?/1) ->
        {:error, :incomplete_phase}

      Enum.uniq(versions) != versions ->
        {:error, :duplicate_phase_version}

      not declares_required?(phases, required) ->
        {:error, {:phase_not_declared, required}}

      true ->
        phases
        |> Enum.flat_map(& &1["milestones"])
        |> Enum.map(& &1["task"])
        |> Enum.reject(&(&1 in ids))
        |> case do
          [] -> :ok
          [first | _] -> {:error, {:unknown_milestone_task, first}}
        end
    end
  end

  defp validate_phases(_phases, _tasks, _required), do: {:error, {:invalid_plan, :invalid_phases}}

  # The phases, then (an interface phase with the simulated users on) its usage task.
  defp validate_phase_plan(phases, tasks, opts) do
    with :ok <- validate_phases(phases, tasks, Keyword.get(opts, :require_phase)) do
      validate_usage_tasks(tasks, phases, opts)
    end
  end

  # --- usage tasks: an interface phase with the simulated users on (FAB-705.4) ----------------

  # ONE task writes the phase's simulated tasks, 3 to 5 replays with ids of the phase, reading
  # the screens it names, cited by a milestone of the phase (runs after `validate_phases/3`).
  # Only with `usage_tasks: true` (`Factory.Conception.Phases.plan_phase/3`); otherwise `:ok`.
  defp validate_usage_tasks(tasks, phases, opts) do
    if Keyword.get(opts, :usage_tasks) == true,
      do:
        usage_owner(
          tasks,
          phases,
          Keyword.get(opts, :require_phase),
          SimulatedUsers.driver(Keyword.get(opts, :surface))
        ),
      else: :ok
  end

  defp usage_owner(tasks, phases, version, driver) do
    owners =
      Enum.filter(
        tasks,
        &(@usage_tasks_file in Enum.map(&1["areas"], fn a -> String.trim(a) end))
      )

    case owners do
      [] -> {:error, {:usage_tasks_invalid, version, :missing}}
      [task] -> usage_task(task, phases, version, driver)
      [_ | _] -> {:error, {:usage_tasks_invalid, version, :several}}
    end
  end

  # A replay of the other driver (a page replay in a terminal plan, or the reverse) is refused
  # first: it can never run the program of this phase (FAB-705.9). So is the real window's
  # (named by its command): it runs only at the milestone, never in a task (FAB-705.10).
  defp usage_task(task, phases, version, driver) do
    commands = for criterion <- task["criteria"], do: command_or_nil(criterion["command"])

    replays =
      for command <- commands,
          {:ok, id} <- [SimulatedUsers.replay_id(command)],
          do: {id, SimulatedUsers.replay_driver(command)}

    windows =
      for command <- commands, SimulatedUsers.replay_driver(command) == :window, do: command

    ids = Enum.map(replays, &elem(&1, 0))

    wrong =
      Enum.find_value(Enum.map(windows, &{&1, :window}) ++ replays, fn {id, other} ->
        if other != driver, do: {:driver, id, driver}
      end)

    case wrong || replay_ids_reason(ids, version) || usage_task_reason(task, phases, version) do
      nil -> :ok
      reason -> {:error, {:usage_tasks_invalid, version, reason}}
    end
  end

  defp replay_ids_reason(ids, version) do
    cond do
      length(ids) not in 3..5 -> {:count, length(ids)}
      (id = first_repeated(ids)) != nil -> {:duplicate_id, id}
      (id = Enum.find(ids, &(not usage_id?(&1, version)))) != nil -> {:id, id}
      true -> nil
    end
  end

  defp usage_task_reason(task, phases, version) do
    cond do
      List.wrap(task["dependencies"]) == [] and List.wrap(task["reads"]) == [] -> :reads_nothing
      not cited?(phases, version, task["id"]) -> :not_a_milestone
      true -> nil
    end
  end

  defp first_repeated(ids) do
    ids
    |> Enum.reduce_while(MapSet.new(), fn id, seen ->
      if MapSet.member?(seen, id),
        do: {:halt, {:repeated, id}},
        else: {:cont, MapSet.put(seen, id)}
    end)
    |> case do
      {:repeated, id} -> id
      _seen -> nil
    end
  end

  defp usage_id?(id, version),
    do: String.match?(id, ~r/^#{Regex.escape(version)}-[A-Za-z0-9_-]+$/)

  defp cited?(phases, version, task_id) do
    Enum.any?(phases, fn phase ->
      phase["version"] == version and Enum.any?(phase["milestones"], &(&1["task"] == task_id))
    end)
  end

  # A roadmap phase plan (`require_phase: id`) declares exactly one phase whose `version` is
  # that id, with at least one milestone: otherwise no phase row exists, the phase can never
  # close and the roadmap stops silently. No requirement: anything goes.
  defp declares_required?(_phases, nil), do: true

  defp declares_required?(phases, id) do
    match?([%{"milestones" => [_ | _]}], Enum.filter(phases, &(&1["version"] == id)))
  end

  defp invalid_phase?(%{"version" => version, "milestones" => milestones})
       when is_list(milestones) do
    blank?(version) or not is_binary(version) or
      Enum.any?(milestones, &invalid_milestone?/1)
  end

  defp invalid_phase?(_phase), do: true

  defp invalid_milestone?(%{"title" => title, "task" => task}),
    do: blank?(title) or not is_binary(title) or is_nil(task)

  defp invalid_milestone?(_milestone), do: true

  defp normalize_phases(phases) do
    Enum.map(phases, fn phase ->
      %{
        version: String.trim(phase["version"]),
        title: phase["title"] |> text_or_empty() |> String.trim(),
        milestones:
          Enum.map(phase["milestones"], &%{title: String.trim(&1["title"]), task: &1["task"]})
      }
    end)
  end

  defp normalize_team(team), do: Enum.map(team, &normalize_specialist/1)

  defp normalize_specialist(specialist) do
    %{
      identifier: String.trim(specialist["identifier"]),
      name: String.trim(specialist["name"]),
      base: specialist["base"] |> List.wrap() |> Enum.map(&String.trim/1),
      project: String.trim(specialist["project"])
    }
  end

  defp normalize(tasks), do: Enum.map(tasks, &normalize_task/1)

  defp normalize_task(task) do
    %{
      id: task["id"],
      title: String.trim(task["title"]),
      goal: String.trim(task["goal"]),
      context: context_with_reads(task["context"], task["reads"]),
      areas: task["areas"] |> Enum.map(&String.trim/1) |> Enum.uniq(),
      criteria: Enum.map(task["criteria"], &normalize_criterion/1),
      dependencies: task["dependencies"] |> List.wrap() |> Enum.uniq(),
      specialist: specialist_or_nil(task["specialist"])
    }
  end

  # What the task reads and does not own travels in its context, as the LAST line.
  defp context_with_reads(context, reads) do
    context = context |> text_or_empty() |> String.trim()

    case reads |> List.wrap() |> Enum.map(&String.trim/1) |> Enum.uniq() do
      [] -> context
      files when context == "" -> "Reads: " <> Enum.join(files, ", ")
      files -> context <> "\n\nReads: " <> Enum.join(files, ", ")
    end
  end

  defp specialist_or_nil(nil), do: nil
  defp specialist_or_nil(identifier), do: String.trim(identifier)

  defp text_or_empty(nil), do: ""
  defp text_or_empty(text), do: text

  defp normalize_criterion(criterion) do
    command = command_or_nil(criterion["command"])

    level =
      cond do
        command != nil -> :executed
        # `String.to_existing_atom/1` failed in a fresh `mix run` when `Criterion` (where the
        # `:judged` atom lives) was not loaded yet; the whitelist keeps the conversion bounded.
        criterion["level"] in @valid_levels -> String.to_atom(criterion["level"])
        true -> :inspected
      end

    # A page replay proves itself only with the app up (R-E3e, FAB-705.4); the terminal replay
    # launches its own program (FAB-705.9).
    needs_app = command != nil and SimulatedUsers.replay_needs_app?(command)

    %{text: String.trim(criterion["text"]), command: command, level: level, needs_app: needs_app}
  end

  defp command_or_nil(nil), do: nil

  defp command_or_nil(command) do
    case String.trim(command) do
      "" -> nil
      command -> command
    end
  end

  # --- write everything in one transaction ------------------------------------------------

  defp write(context, project, plan, run) do
    %{tasks: tasks, team: team, phases: phases, stack_proposal: proposal} = plan
    next = next_number(project)

    stack_attrs =
      if context.defined?,
        do: nil,
        else: context.request |> stack_attrs(proposal) |> profile_fallback(project)

    project
    |> build_multi(tasks, team, phases, next, stack_attrs)
    |> record_planning(tasks, run)
    |> Repo.transaction()
    |> case do
      {:ok, changes} ->
        written = Map.get(changes, :project, project)
        {:ok, %{project: written, tasks: written_tasks(changes, tasks)}}

      {:error, step, reason, _changes} ->
        {:error, {:write_failed, step, reason}}
    end
  end

  defp next_number(project) do
    Task
    |> from(where: [project_id: ^project.id], select: [:code])
    |> Repo.all()
    |> Enum.map(&number_from_code(&1.code))
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  defp number_from_code(code) do
    case Regex.run(~r/^T-(\d+)/i, code) do
      [_, number] -> String.to_integer(number)
      _other -> 0
    end
  end

  defp code(number), do: "T-#{number |> Integer.to_string() |> String.pad_leading(3, "0")}"

  # --- the stack: only the agent's PROPOSAL here; `Factory.Stack.resolve/2` decides -----------

  defp stack_proposal(raw) do
    case raw["type"] do
      type when is_binary(type) and type != "" ->
        %{type: type, stack: List.wrap(raw["stack"]), deviation: deviation(raw["deviation"])}

      _type ->
        nil
    end
  end

  defp deviation(%{"criterion" => criterion, "reason" => reason}) when is_binary(reason) do
    case Enum.find(Stack.deviation_criteria(), &(Atom.to_string(&1) == criterion)) do
      nil -> nil
      atom -> %{criterion: atom, reason: reason}
    end
  end

  defp deviation(_deviation), do: nil

  # `nil` means "do not touch the project": no `type`, or a type the resolver refuses.
  defp stack_attrs(_request, nil) do
    Logger.warning("Planner: plan without type/stack; the project keeps stack: [].")
    nil
  end

  defp stack_attrs(request, proposal) do
    case Stack.resolve(request, proposal) do
      {:ok, result} ->
        log_accepted_deviation(result)
        %{type: result.type, stack: result.labels, stack_fixed: result.fixed_by_user}

      {:error, :unknown_type} ->
        Logger.warning(
          "Planner: Stack.resolve/2 refused type #{inspect(proposal.type)} (unknown_type); " <>
            "the project keeps stack: []."
        )

        nil
    end
  end

  # When the resolver decided no stack (`nil`, or an empty one), the project's profile - derived
  # from disk by code - fills it, but only for a project with no stored stack that the user did
  # not fix (FAB-707.14). A stack the resolver decided is never overwritten.
  defp profile_fallback(nil, project), do: profile_attrs(project)
  defp profile_fallback(%{stack: []} = attrs, project), do: profile_attrs(project) || attrs
  defp profile_fallback(attrs, _project), do: attrs

  defp profile_attrs(%Project{stack: [], stack_fixed: false} = project) do
    case Profile.derive(project.path).stack do
      [] -> nil
      stack -> %{stack: stack}
    end
  end

  defp profile_attrs(_project), do: nil

  defp log_accepted_deviation(%{deviation: nil}), do: :ok

  defp log_accepted_deviation(%{deviation: deviation, type: type, labels: labels}) do
    Logger.info(
      "Planner: deviation from the default stack of #{inspect(type)} accepted " <>
        "(criterion: #{deviation.criterion}, reason: #{deviation.reason}); " <>
        "stack: #{inspect(labels)}."
    )
  end

  defp insert_stack(multi, _project, nil), do: multi

  defp insert_stack(multi, project, attrs),
    do: Multi.update(multi, :project, Project.changeset(project, attrs))

  defp build_multi(project, tasks, team, phases, next_number, stack_attrs) do
    Multi.new()
    |> insert_team(project, team)
    |> insert_tasks(project, tasks, &code(next_number + &1), %{})
    |> insert_phases(project, phases)
    |> insert_stack(project, stack_attrs)
  end

  # The planner's own run costs money too. A cycle needs a task, so the cost is recorded on the
  # first task of the plan, under the role `plan` (distinct from the `planner` of a replan),
  # which keeps it out of that task's builder history and lets `Autopilot.History.planning_spent/1`
  # find it.
  defp record_planning(multi, [first | _] = tasks, run) do
    Multi.run(multi, :planning, fn repo, changes ->
      task = Map.fetch!(changes, {:task, first.id})

      cycle =
        repo.insert!(
          Cycle.changeset(%Cycle{}, %{
            task_id: task.id,
            number: 1,
            role: "plan",
            outcome: "planned",
            report: "Planned the project: #{length(tasks)} task(s)."
          })
        )

      dispatch =
        repo.insert!(
          Dispatch.changeset(%Dispatch{}, Map.put(run[:dispatch], :cycle_id, cycle.id))
        )

      run[:usages]
      |> Enum.with_index(1)
      |> Enum.each(fn {attrs, turn} ->
        repo.insert!(
          Usage.changeset(
            %Usage{},
            attrs |> Map.put(:turn, turn) |> Map.put(:dispatch_id, dispatch.id)
          )
        )
      end)

      {:ok, cycle}
    end)
  end

  defp insert_tasks(multi, project, tasks, code_for, extra) do
    tasks
    |> Enum.with_index()
    |> Enum.reduce(multi, fn {task, index}, multi ->
      multi
      |> insert_task(project, task, code_for.(index), extra)
      |> insert_areas(task)
      |> insert_criteria(task)
    end)
    |> insert_dependencies(tasks)
  end

  defp insert_phases(multi, project, phases) do
    phases
    |> Enum.with_index(1)
    |> Enum.reduce(multi, fn {phase, position}, multi ->
      multi
      |> Multi.insert(
        {:phase, position},
        Phase.changeset(%Phase{}, %{
          project_id: project.id,
          version: phase.version,
          title: phase.title,
          position: position
        })
      )
      |> insert_milestones(phase, position)
    end)
  end

  defp insert_milestones(multi, phase, phase_position) do
    phase.milestones
    |> Enum.with_index(1)
    |> Enum.reduce(multi, fn {milestone, position}, multi ->
      Multi.insert(multi, {:milestone, phase_position, position}, fn changes ->
        Milestone.changeset(%Milestone{}, %{
          phase_id: Map.fetch!(changes, {:phase, phase_position}).id,
          title: milestone.title,
          task_code: Map.fetch!(changes, {:task, milestone.task}).code,
          position: position
        })
      end)
    end)
  end

  # The team goes in BEFORE the tasks: inserting each task (below) must read the id of the
  # already inserted specialist to fill `specialist_id`, and `Ecto.Multi` resolves each
  # function operation against the changes accumulated only UP TO THAT POINT, so insertion
  # order is execution order.
  defp insert_team(multi, project, team) do
    Enum.reduce(team, multi, fn specialist, multi ->
      attrs = specialist_attrs(project.id, specialist)

      multi
      |> Multi.update_all(
        {:deactivate_specialist, specialist.identifier},
        deactivate_specialist_query(project.id, specialist.identifier),
        []
      )
      |> Multi.insert(
        {:specialist, specialist.identifier},
        Specialist.changeset(%Specialist{}, attrs)
      )
    end)
  end

  # The SAME versioning rule as `Factory.Team.define/2` (deactivate the active row, insert the
  # new one), inside the plan's own transaction.
  defp deactivate_specialist_query(project_id, identifier) do
    from(s in Specialist,
      where: s.project_id == ^project_id and s.identifier == ^identifier and s.active,
      update: [set: [active: false, updated_at: ^DateTime.utc_now()]]
    )
  end

  defp specialist_attrs(project_id, specialist) do
    entries = Enum.map(specialist.base, &SpecialistCatalog.get/1)

    %{
      project_id: project_id,
      identifier: specialist.identifier,
      name: specialist.name,
      prompt: specialist_prompt(entries, specialist.project),
      origin: specialist_origin(entries),
      base: specialist_base(entries),
      active: true
    }
  end

  defp specialist_origin([]), do: :synthesized
  defp specialist_origin(_entries), do: :catalog

  defp specialist_base([]), do: nil

  defp specialist_base(entries),
    do: Enum.map_join(entries, "+", &"#{&1.id}@#{&1.fields["version"]}")

  # The body of each base entry, IN THE DECLARED ORDER, followed by the `project` block: the
  # text only whoever planned this project can write (area files, invariants, the command
  # that proves the criterion). Synthesized (no base) is just the `project` block.
  defp specialist_prompt(entries, project_text) do
    (Enum.map(entries, & &1.body) ++ [String.trim(project_text)])
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp insert_task(multi, project, task, code, extra) do
    attrs =
      Map.merge(extra, %{
        project_id: project.id,
        code: code,
        title: task.title,
        goal: task.goal,
        context: task.context
      })

    Multi.insert(multi, {:task, task.id}, fn changes ->
      Task.changeset(%Task{}, with_specialist(attrs, changes, task.specialist))
    end)
  end

  # A task without a specialist keeps whatever `extra` gave it (a replan's substitutes inherit
  # the original's); one that names a specialist of the plan's team gets that row.
  defp with_specialist(attrs, _changes, nil), do: attrs

  defp with_specialist(attrs, changes, identifier),
    do: Map.put(attrs, :specialist_id, specialist_id(changes, attrs.project_id, identifier))

  # The plan's own team first; otherwise the project's active row of that identifier (R-U53).
  defp specialist_id(changes, project_id, identifier) do
    case Map.fetch(changes, {:specialist, identifier}) do
      {:ok, specialist} ->
        specialist.id

      :error ->
        Repo.one!(
          from s in Specialist,
            where: s.project_id == ^project_id and s.identifier == ^identifier and s.active,
            select: s.id
        )
    end
  end

  defp insert_areas(multi, task) do
    task.areas
    |> Enum.with_index()
    |> Enum.reduce(multi, fn {path, index}, multi ->
      Multi.insert(multi, {:area, task.id, index}, fn changes ->
        Area.changeset(%Area{}, %{
          task_id: Map.fetch!(changes, {:task, task.id}).id,
          path: path
        })
      end)
    end)
  end

  defp insert_criteria(multi, task) do
    task.criteria
    |> Enum.with_index()
    |> Enum.reduce(multi, fn {criterion, index}, multi ->
      Multi.insert(multi, {:criterion, task.id, index}, fn changes ->
        Criterion.changeset(%Criterion{}, %{
          task_id: Map.fetch!(changes, {:task, task.id}).id,
          text: criterion.text,
          command: criterion.command,
          level: criterion.level,
          needs_app: Map.get(criterion, :needs_app, false)
        })
      end)
    end)
  end

  defp insert_dependencies(multi, tasks) do
    Enum.reduce(tasks, multi, &insert_task_dependencies/2)
  end

  defp insert_task_dependencies(task, multi) do
    task.dependencies
    |> Enum.with_index()
    |> Enum.reduce(multi, fn {depends_on, index}, multi ->
      Multi.insert(multi, {:dependency, task.id, index}, fn changes ->
        Dependency.changeset(%Dependency{}, %{
          task_id: Map.fetch!(changes, {:task, task.id}).id,
          depends_on_id: Map.fetch!(changes, {:task, depends_on}).id
        })
      end)
    end)
  end

  defp written_tasks(changes, tasks) do
    tasks
    |> Enum.map(&Map.fetch!(changes, {:task, &1.id}))
    |> Enum.map(&Repo.preload(&1, [:areas, :criteria, :dependencies]))
  end

  # --- replanning mode ----------------------------------------------------------------------

  defp replan_request(task, reason) do
    areas = Enum.map_join(task.areas, "\n", &"- #{&1.path}")

    criteria =
      Enum.map_join(task.criteria, "\n", fn c ->
        "- #{c.text}" <> if(c.command, do: " (`#{c.command}`)", else: "")
      end)

    """
    REPLANNING MODE (see the "Replanning mode" section of your doctrine).

    Task #{task.code} — #{task.title} cannot continue.
    Reason: #{reason}

    Goal: #{task.goal}

    Context: #{task.context}

    Areas:
    #{areas}

    Criteria:
    #{criteria}

    Reports of its cycles, oldest first:

    #{cycle_reports(task)}

    Split it into #{@replan_min_tasks} to #{@replan_max_tasks} smaller tasks. Answer with the
    JSON block, in the usual format.
    """
  end

  defp cycle_reports(task) do
    cycles =
      Repo.all(
        from c in Cycle,
          where: c.task_id == ^task.id,
          order_by: [desc: c.id],
          limit: @reports_kept
      )

    case Enum.reverse(cycles) do
      [] ->
        "(no cycle was recorded)"

      cycles ->
        Enum.map_join(cycles, "\n\n", fn c ->
          "[cycle #{c.number} · #{c.role} · #{c.outcome}]\n" <>
            String.slice(c.report || "", 0, @report_chars)
        end)
    end
  end

  defp write_replan(task, substitutes, reason, responses, model) do
    extra = %{
      replanned_from_id: task.id,
      priority: task.priority,
      specialist_id: task.specialist_id
    }

    cancel_opts =
      [role: "planner", outcome: "replanned", report: "Replanned: " <> reason] ++
        run_opts(responses, model)

    Multi.new()
    |> insert_tasks(task.project, substitutes, &substitute_code(task.code, &1), extra)
    |> Transition.append(task.id, :cancelled, cancel_opts)
    |> Multi.run(:inherit, fn repo, changes ->
      inherit_dependencies(repo, task, substitutes, changes)
    end)
    |> Multi.run(:rewire, fn repo, changes ->
      rewire_dependents(repo, task, substitutes, changes)
    end)
    |> Repo.transaction()
    |> Transition.announce()
    |> case do
      {:ok, changes} ->
        {:ok, %{cancelled: changes.task, tasks: written_tasks(changes, substitutes)}}

      # The rollback took the planner's cost with it: it is recorded as a refused plan's is.
      {:error, step, error, _changes} ->
        fail_replan(task, {:write_failed, step, error}, responses, model)
    end
  end

  # The substitutes that start the chain (no dependency among themselves) take over what the
  # original waited for; the rest reach it through them.
  defp inherit_dependencies(repo, task, substitutes, changes) do
    inherited =
      repo.all(from d in Dependency, where: d.task_id == ^task.id, select: d.depends_on_id)

    for sub <- substitutes, sub.dependencies == [], depends_on <- inherited do
      repo.insert!(
        Dependency.changeset(%Dependency{}, %{
          task_id: Map.fetch!(changes, {:task, sub.id}).id,
          depends_on_id: depends_on
        })
      )
    end

    {:ok, :inherited}
  end

  # Whoever waited for the original now waits for ALL the substitutes.
  defp rewire_dependents(repo, task, substitutes, changes) do
    dependents = repo.all(from d in Dependency, where: d.depends_on_id == ^task.id)
    repo.delete_all(from d in Dependency, where: d.depends_on_id == ^task.id)

    for dependent <- dependents, sub <- substitutes do
      repo.insert!(
        Dependency.changeset(%Dependency{}, %{
          task_id: dependent.task_id,
          depends_on_id: Map.fetch!(changes, {:task, sub.id}).id
        })
      )
    end

    {:ok, length(dependents)}
  end

  # The run that did not produce a plan still cost money: it is recorded (and nothing else).
  defp fail_replan(task, error, responses, model) do
    run = run_opts(responses, model)

    Repo.transaction(fn ->
      cycle =
        Repo.insert!(
          Cycle.changeset(%Cycle{}, %{
            task_id: task.id,
            number: free_planner_number(task),
            role: "planner",
            outcome: "failed",
            report: "Replanning refused: " <> inspect(error)
          })
        )

      dispatch =
        Repo.insert!(
          Dispatch.changeset(%Dispatch{}, Map.put(run[:dispatch], :cycle_id, cycle.id))
        )

      run[:usages]
      |> Enum.with_index(1)
      |> Enum.each(fn {attrs, turn} ->
        Repo.insert!(
          Usage.changeset(
            %Usage{},
            attrs |> Map.put(:turn, turn) |> Map.put(:dispatch_id, dispatch.id)
          )
        )
      end)
    end)

    {:error, error}
  end

  # `(task, number, role)` is unique: a second refused run on the same task takes the next free
  # number instead of failing to record its cost.
  defp free_planner_number(task) do
    taken =
      Repo.all(
        from c in Cycle, where: c.task_id == ^task.id and c.role == "planner", select: c.number
      )

    Enum.find(max(task.attempts, 1)..(max(task.attempts, 1) + length(taken)), &(&1 not in taken))
  end

  # What is recorded for the planner's own run: provider, model and the priced usage.
  defp run_opts(responses, model) do
    usages =
      responses
      |> Enum.with_index(1)
      |> Enum.map(fn {response, turn} ->
        {:ok, record} = CostUsage.to_record(model, response.usage, dispatch_id: 0, turn: turn)
        record
      end)

    [
      dispatch: %{
        provider: inspect(Provider.configured()),
        model: model,
        turns: max(Enum.sum_by(responses, & &1.turns), 1)
      },
      usages: usages
    ]
  end
end
