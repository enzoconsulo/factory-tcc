defmodule Factory.Queue.Worker.Session do
  @moduledoc """
  The agent's session: the doctrine and the initial message, the tools of the role, the run
  under `Factory.Agents.Supervisor` (the `receive` stays in the job's process), the reports it
  leaves, and the verifier's choice between a session and none.

  Part of `Factory.Queue.Worker`, which holds the job and the orchestration; the functions here
  are called by it and by its other parts, never from outside the queue.
  """

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Factory.Agents.Loop
  alias Factory.Agents.Supervisor, as: AgentSupervisor
  alias Factory.Agents.Tools, as: AgentTools
  alias Factory.Catalog.Levers
  alias Factory.Conception
  alias Factory.Conception.Phases
  alias Factory.Criteria
  alias Factory.Criteria.Suite
  alias Factory.Delivery
  alias Factory.Dispatch
  alias Factory.Gates.Verifier
  alias Factory.InterfaceGate
  alias Factory.Memory.Context
  alias Factory.Provider
  alias Factory.Publishing.Git
  alias Factory.Queue.Battery
  alias Factory.Queue.Worker.Judge
  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Repo
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task
  alias Factory.Tools.CatalogEntry
  alias Factory.Tools.ReportResult
  alias Factory.Tracks

  @catalog_line_roles [:builder, :verifier, :reviewer]

  @doctrine_by_role %{
    builder: "builder.md",
    verifier: "verifier.md",
    reviewer: "reviewer.md"
  }
  # Safety net only: the loop has its own caps and `:on_crash` covers death; this `receive`
  # must just not wait forever if both fail at once.
  @agent_wait :timer.minutes(30)

  @closed_report "No commit, and every criterion ran green in the task's tree: the milestone's " <>
                   "failure did not reproduce here. Closed without a review session; the " <>
                   "milestone runs again."

  @already_green_report "Every criterion already runs green in the task's tree: the milestone's " <>
                          "failure did not reproduce here. No builder session."

  # Runs the agent, or, when the machine alone decides the verifier gate, skips the session and
  # answers with an empty summary (no turns, no usage, no spend): the cycle and the dispatch are
  # still recorded and the stop event still fires.
  @doc false
  def run_or_skip(task, :verifier, plan, results, opts) do
    track = Tracks.for_domain(task.project.domain)

    if Verifier.agent_needed?(track, results, verifier_agent_mode(opts)) and
         not Judge.waits_for_suite_owner?(task, results) do
      message =
        plan.message <> "\n\n" <> Verifier.mechanical_block(Criteria.report(results))

      message = Context.append(%{text: message}, Dispatch.memory_block(task))

      case run_agent(task, :verifier, %{plan | message: message}, opts) do
        {:finished, summary} -> {:finished, Map.put(summary, :mechanical, results)}
        other -> other
      end
    else
      {:finished, no_session_summary(results)}
    end
  end

  def run_or_skip(task, :reviewer, plan, _mechanical, opts) do
    if green_empty_corrective?(task) do
      Logger.info("queue: task #{task.id} - closed without a review session (R-Z43)")

      {:finished,
       Map.merge(no_session_summary([]), %{
         final_text: "[conformance] conforming",
         closed_report: @closed_report
       })}
    else
      message =
        plan.message <>
          delivery_block(task) <> InterfaceGate.review_block(task) <> diff_block(task)

      run_agent(task, :reviewer, %{plan | message: message}, opts)
    end
  end

  def run_or_skip(task, :builder, plan, _mechanical, opts) do
    if green_already?(task, opts) do
      Logger.info("queue: task #{task.id} - no builder session, criteria already green (R-Z47)")

      {:finished, Map.put(no_session_summary([]), :closed_report, @already_green_report)}
    else
      message =
        Context.append(
          %{text: plan.message <> delivery_block(task)},
          Keyword.get(opts, :inheritance)
        )

      run_agent(task, :builder, %{plan | message: message}, opts)
    end
  end

  # R-Z47: the first dispatch of a milestone's corrective whose criteria already run green in its
  # own tree (the failure did not reproduce): no session, the task goes on to the verifier, whose
  # full pass and the reviewer's R-Z43 close it. Red, inconclusive, wall, git failing or any doubt:
  # the session as always, and the result never reaches its message.
  # shortcut: the criteria run twice when this is green (here and in the verifier); machine time,
  # not a session.
  defp green_already?(task, opts) do
    executed_milestone_corrective?(task) and
      not Repo.exists?(from(c in Cycle, where: c.task_id == ^task.id)) and
      no_commit?(task) and
      case MechanicalPass.criteria_results(task, opts) do
        [_ | _] = results -> Enum.all?(results, &(&1.state == :passed))
        _ -> false
      end
  rescue
    _ -> false
  end

  # A milestone's corrective (cited by a milestone row) whose criteria are all `:executed`: the
  # one condition of R-Z43 (reviewer) and R-Z47 (builder).
  defp executed_milestone_corrective?(task) do
    task.criteria != [] and Enum.all?(task.criteria, &(&1.level == :executed)) and
      Phases.milestone_corrective?(task)
  end

  defp no_commit?(task) do
    match?(
      {:ok, %{commits: []}},
      Git.task_diff(task.project.path, task.code, Enum.map(task.areas, & &1.path))
    )
  end

  # R-Z43: a milestone's corrective (cited by a milestone row) with no commit and only `:executed`
  # criteria. The task is in review, so the verifier's mechanical pass approved them all this
  # cycle: nothing for a reviewer to read. Git failing, or any doubt: the session as always.
  defp green_empty_corrective?(task),
    do: executed_milestone_corrective?(task) and no_commit?(task)

  # The reviewer's message ends with the task's committed diff (after the cached prefix, like the
  # verifier's `<mechanical-pass>`): what the machine knows for free is not hunted with turns.
  # No commit: a `commits="0"` block says so (R-Z40), so "nothing changed" is not read as "the diff
  # was lost". Git failing: no block (a warning in the log), the dispatch goes on.
  # R-Z53: a task whose areas hold a file of the delivery package reads what the gate will ask,
  # computed on its tree; any other task, nothing.
  defp delivery_block(task) do
    paths = Enum.map(task.areas, & &1.path)

    if Enum.any?(paths, &(&1 in Delivery.package_files())) do
      "

<delivery-package>
" <>
        Enum.join(Delivery.requirements(task.project.path), "
") <>
        "
Where the task text and this section disagree, this section prevails: it is what the " <>
        "delivery gate checks.
</delivery-package>"
    else
      ""
    end
  end

  defp diff_block(task) do
    areas = Enum.map(task.areas, & &1.path)

    case Git.task_diff(task.project.path, task.code, areas) do
      {:ok, %{commits: []}} ->
        "\n\n<diff commits=\"0\">\nThis task has no commit: its builder changed nothing in the areas. " <>
          "The executed criteria ran on the tree as it is.\n</diff>"

      {:ok, diff} ->
        diff |> Map.put(:absent, absent_areas(task, areas)) |> render_diff()

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} - the reviewer's diff could not be built: #{inspect(reason)}"
        )

        ""
    end
  end

  # The areas that hold no file: the commit carried the others (`Git.commit/4`, R-N7) and the
  # reviewer judges, under conformance, whether the task needed them. Git failing: none said.
  defp absent_areas(task, areas) do
    case Git.absent(task.project.path, areas) do
      {:ok, absent} ->
        absent

      {:error, reason} ->
        Logger.warning(
          "queue: task #{task.id} - the areas with no file could not be read: #{inspect(reason)}"
        )

        []
    end
  end

  defp render_diff(diff) do
    commits = Enum.join(diff.commits, " ")

    note =
      if diff.truncated? do
        "\n\n[patch truncated: these files are NOT shown, read them with `read`: " <>
          Enum.join(diff.omitted, ", ") <> "]"
      else
        ""
      end

    foreign =
      case diff.foreign do
        [] ->
          ""

        hashes ->
          "[other commits changed these paths between this task's commits (" <>
            Enum.join(hashes, " ") <>
            "); the patch shows this task's commits one by one]\n\n"
      end

    absent =
      case diff.absent do
        [] ->
          ""

        areas ->
          "[areas of this task with no file in the repository: " <>
            Enum.join(areas, ", ") <>
            ". The commit carried the other areas and nothing was decided about these: " <>
            "judge under conformance whether the request needs them]\n\n"
      end

    "\n\n" <>
      ~s(<diff commits="#{commits}" truncated="#{diff.truncated?}">\n) <>
      diff.stat <> "\n\n" <> foreign <> absent <> diff.patch <> note <> "\n</diff>"
  end

  @doc false
  def verifier_agent_mode(opts) do
    Keyword.get_lazy(opts, :verifier_agent, fn ->
      Application.get_env(:factory, :verifier_agent, :when_needed)
    end)
  end

  @doc false
  def no_session_summary(results) do
    %{
      outcome: :end_turn,
      turns: 0,
      spent_usd: 0.0,
      usages: [],
      messages: [],
      reports: [],
      requested_entries: [],
      mechanical: results,
      no_session: true
    }
  end

  # The dispatch of a verification with no session records model "none".
  @doc false
  def plan_for(plan, %{no_session: true}), do: %{plan | model: "none"}
  def plan_for(plan, _summary), do: plan

  # Under a `:full_agent` provider (the CLI) the doctrine band leaves the message and travels as
  # the request's prefix, which the adapter puts in the system prompt: same bytes on every task of
  # the project and role, so the next session reads it from the cache. Any other provider, or a
  # message that does not hold the band exactly once, keeps the whole message as it always was.
  defp split_doctrine(%{message: message} = plan) do
    doctrine = Map.get(plan, :doctrine)

    with :full_agent <- Provider.family(Provider.configured()),
         {:ok, rest} <- Dispatch.without_doctrine(message, doctrine) do
      {[%Factory.Provider.Block{text: doctrine, cache_breakpoint: true}], rest}
    else
      _ -> {[], message}
    end
  end

  defp run_agent(task, role, plan, opts) do
    owner = self()
    ref = make_ref()
    {prefix, content} = split_doctrine(plan)
    messages = [%{role: :user, content: content}]

    # In-memory collector for `report_result` calls: the `cycles` row only exists at the END
    # of the dispatch. It lives and dies with this dispatch.
    {:ok, collector} = ReportResult.start_collector()
    {:ok, catalog_log} = CatalogEntry.start_log()

    function = fn ->
      result =
        Loop.run(
          task_id: task.id,
          root: task.project.path,
          model: plan.model,
          role: Atom.to_string(role),
          prefix: prefix,
          messages: messages,
          max_turns: plan.max_turns,
          tools:
            tools_for(
              task,
              role,
              injected_entries(plan, task, role),
              collector,
              catalog_log,
              opts
            ),
          run_prefixes: Criteria.rehearsable_commands(task.criteria)
        )

      send(owner, {ref, :finished, result})
    end

    on_crash = fn _task_id, reason -> send(owner, {ref, :dead, reason}) end

    {:ok, _pid} = AgentSupervisor.start_agent(task.id, role, function, on_crash: on_crash)

    result =
      receive do
        {^ref, :finished, {:ok, summary}} ->
          summary = Map.put(summary, :requested_entries, CatalogEntry.requested(catalog_log))
          {:finished, attach_reports(summary, collector)}

        {^ref, :dead, reason} ->
          {:dead, reason}
      after
        @agent_wait -> {:dead, :no_response}
      end

    ReportResult.stop_collector(collector)
    CatalogEntry.stop_log(catalog_log)
    result
  end

  # Under the `claude` CLI `report_result` is served by `ClaudeCLI.ToolServer` from the same
  # bound tools; with the server off the collector stays empty and the report lives in the
  # fenced block of the final text. A real report always wins.
  defp attach_reports(summary, collector) do
    case ReportResult.reports(collector) do
      [] -> Map.put(summary, :reports, reports_from_final_text(summary))
      reports -> Map.put(summary, :reports, reports)
    end
  end

  defp reports_from_final_text(summary) do
    {reports, _warnings} = ReportResult.extract_from_text(final_message(summary))
    reports
  end

  # `role in @roles` is always known to the catalog, so `{:ok, _}` is an assertion.
  defp tools_for(task, role, injected, collector, catalog_log, opts) do
    {:ok, tools} =
      AgentTools.build(
        Atom.to_string(role),
        task.project.path,
        task.areas,
        collector,
        [
          catalog_log: catalog_log,
          hints: %{
            injected: injected,
            stack: task.project.stack || [],
            surface: Conception.surface(task.project)
          }
        ] ++ battery_option(task, role, opts) ++ run_runner_option(opts)
      )

    tools
  end

  # `opts[:run_runner]` (a double of `Command.run/4`, for the foundation proof) reaches the
  # agent's `run` tool as its `:runner`, like `:setup_runner` reaches the machine's installer.
  # Absent, nothing changes.
  defp run_runner_option(opts) do
    case Keyword.get(opts, :run_runner) do
      nil -> []
      runner -> [runner: runner]
    end
  end

  # The `run` tool of a builder (or of the verifier's session) waits for the battery slot only
  # when it runs what the verifier runs: a rehearsable criterion or the suite.
  defp battery_option(task, role, opts) when role in [:builder, :verifier] do
    case MechanicalPass.battery_slot(opts) do
      nil ->
        []

      slot ->
        slot = if role == :builder, do: builder_slot(slot), else: slot

        [
          battery: %{
            commands: battery_commands(task),
            enter: fn -> Battery.enter(task.project_id, slot) end,
            leave: fn -> Battery.leave(task.project_id, slot) end
          }
        ]
    end
  end

  defp battery_option(_task, _role, _opts), do: []

  # A builder's `run` waits inside one tool call, and the session's prompt cache lives five
  # minutes (`ClaudeCLI.cache_env/0`): past that, the next turn writes the whole context again
  # and the slot in flight sat idle. So a builder waits at most `:builder_battery_wait_ms`
  # (4 min) and gets the busy refusal, free to do something else and try again. The verifier
  # keeps the long wait: its battery is the gate. `nil` is `Battery.enter/2`'s default (the
  # suite's timeout plus a minute).
  defp builder_slot(slot) do
    cap = Application.get_env(:factory, :builder_battery_wait_ms, 240_000)
    %{slot | wait_ms: min(slot.wait_ms || Suite.default_timeout() + 60_000, cap)}
  end

  defp battery_commands(task) do
    suite =
      case Suite.command(task.project.path, detect: false) do
        {:ok, command, _origin} -> [command]
        _ -> []
      end

    Enum.uniq(Criteria.rehearsable_commands(task.criteria) ++ suite)
  end

  # What the plan injected, not a recomputation (the selection ran once, in the plan). A plan
  # built without it (a test seam) recomputes, without registering gaps again.
  @doc false
  def injected_entries(%{entries: %{project: _, task: _} = planned}, _task, _role),
    do: Dispatch.recorded(planned)

  def injected_entries(_plan, task, role), do: Dispatch.entries(task, gap: :none, role: role)

  @doc false
  def initial_message(task, role, model, planned) do
    # The verifier's memory block is added only if its gate needs an agent (`run_or_skip/5`).
    {:ok, prefix} =
      Dispatch.build(task, role, doctrine_for(task, role),
        model: model,
        planned: planned,
        memory: role != :verifier
      )

    {prefix.text, Dispatch.doctrine_text(prefix)}
  end

  @doc """
  The doctrine (role text) `task` receives for `role`, chosen by the project's track
  (`Factory.Tracks.for_domain/1`). Public so tests can inspect what reaches the agent.
  """
  @spec doctrine_for(Task.t(), atom(), keyword()) :: String.t()
  def doctrine_for(task, role, opts \\ []) do
    text =
      task.project.domain
      |> Tracks.for_domain()
      |> doctrine_file(role)
      |> read_doctrine()

    if Levers.on?(:l2, opts) and role in @catalog_line_roles,
      do: text <> "\n" <> catalog_line() <> "\n",
      else: text
  end

  # Lever L2 (FAB-707.23): one line, in the builder, verifier and reviewer doctrines of both
  # tracks, telling the role to call `catalog(id)` for index entries that match its work.
  defp catalog_line do
    :factory
    |> Application.app_dir("priv")
    |> Path.join("doctrine/catalog-line.md")
    |> File.read!()
    |> String.trim()
  end

  defp doctrine_file(:software, role), do: Map.fetch!(@doctrine_by_role, role)
  defp doctrine_file(:generic, role), do: "generic/#{Tracks.agent(:generic, role)}.md"

  defp read_doctrine(file) do
    :factory
    |> Application.app_dir("priv")
    |> Path.join("doctrine/#{file}")
    |> File.read!()
  end

  # What the agent CONCLUDED: the text of the message that ended its session. A session that
  # ended with no message (turn cap, error) has none, and then the last assistant text on the
  # way is the best there is. Never the narration of every turn.
  @doc false
  def final_message(%{final_text: text}) when is_binary(text), do: text

  def final_message(summary) do
    summary.messages
    |> Enum.filter(&(&1.role == :assistant))
    |> Enum.map(&message_text/1)
    |> Enum.reject(&(&1 == ""))
    |> List.last("")
  end

  defp message_text(%{content: blocks}) do
    blocks
    |> List.wrap()
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", &(&1[:text] || ""))
  end
end
