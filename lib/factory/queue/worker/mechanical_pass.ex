defmodule Factory.Queue.Worker.MechanicalPass do
  @moduledoc """
  The mechanical pass of the verifier gate: the task's criteria and the project suite, run once
  per execution before any session, after the work is committed (with the retry of a commit git
  refused) and, in `:worktree`, after the branch is rebased on the main.

  Part of `Factory.Queue.Worker`, which holds the job and the orchestration; the functions here
  are called by it and by its other parts, never from outside the queue.
  """

  require Logger

  alias Factory.Conception.Phases
  alias Factory.Criteria.Suite
  alias Factory.Delivery
  alias Factory.InterfaceGate
  alias Factory.InterfaceGate.Page
  alias Factory.Management.CiFile
  alias Factory.Management.Paths
  alias Factory.Milestone.Gates
  alias Factory.Milestone.Review
  alias Factory.Milestone.Server
  alias Factory.Planner.CriterionFiles
  alias Factory.Publishing.Git
  alias Factory.Queue.Battery
  alias Factory.Queue.ProjectGate
  alias Factory.Queue.Worker
  alias Factory.Queue.Worker.Commit
  alias Factory.Queue.Worker.Mainline
  alias Factory.Queue.Worker.Walls
  alias Factory.Queue.Workspace
  alias Factory.Tools.Command
  alias Factory.Tracks

  # The mechanical pass of the verifier gate (criteria + the project suite), run ONCE per
  # execution BEFORE any session; the judgement reuses these same results. In `:worktree` mode it
  # starts by putting the task's branch on top of the main: a conflict is ONE failed implicit
  # criterion (the others would run on an old base), git failing is a wall.
  @doc false
  def mechanical_pass(task, :verifier, opts) do
    case Mainline.rebase_on_main(task, opts) do
      :ok -> verify_committed(task, opts)
      {:conflict, result} -> [result]
      {:wall, seconds} -> {:wall, seconds}
      {:halt, motive} -> {:halt, motive}
    end
  end

  def mechanical_pass(_task, _role, _opts), do: nil

  # In `:worktree` mode the verifier proves, and integrates, only what is COMMITTED on the task's
  # branch. Work still loose in the areas means the builder's commit was refused by git (a hook,
  # a lock): the system repeats it. A lock is a wall (counted); any other refusal is ONE failed
  # implicit criterion carrying git's output, so the builder learns what to fix. `:shared` has no
  # `:main_root` and skips this.
  defp verify_committed(task, opts) do
    with true <- Keyword.has_key?(opts, :main_root),
         {:ok, [_ | _]} <-
           Git.uncommitted(task.project.path, Enum.map(task.areas, & &1.path)) do
      retry_commit(task, opts)
    else
      _ -> run_criteria(task, opts)
    end
  end

  defp retry_commit(task, opts) do
    case Commit.git_commit(task, opts) do
      {:ok, _output} ->
        retried_note(task, opts)

      {:error, {:git_failed, %{stdout: output}}} = error ->
        cond do
          String.contains?(output, "nothing to commit") -> run_criteria(task, opts)
          git_lock?(output) -> commit_wall(task, error)
          true -> [undelivered(output)]
        end

      {:error, {:refused, text}} ->
        [undelivered(text)]

      {:error, reason} ->
        [undelivered(inspect(reason))]
    end
  rescue
    error -> [undelivered(Exception.message(error))]
  end

  defp retried_note(task, opts) do
    note =
      case Git.hash(task.project.path) do
        {:ok, hash} -> "Commit retried by the verifier: `#{hash}`"
        {:error, _} -> "Commit retried by the verifier."
      end

    case run_criteria(task, opts) do
      {:wall, _seconds} = wall -> wall
      {:retried, gate_note, results, opts} -> {:retried, note <> "

" <> gate_note, results, opts}
      results -> {:retried, note, results, opts}
    end
  end

  defp commit_wall(task, {:error, {:git_failed, %{stdout: output}}}) do
    Logger.warning("queue: task #{task.id} - the verifier's commit hit a git lock: " <> output)

    Walls.integration_wall(
      task,
      :verifier,
      Mainline.integration_wall_seconds(),
      "the commit of the work was blocked by a git lock: " <> output
    )
  end

  defp git_lock?(output) do
    Regex.match?(~r/index\.lock|cannot lock ref|another git process/i, output)
  end

  defp undelivered(output) do
    %{
      text: "the work is committed on the task's branch",
      command: "git commit",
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

  # In `:worktree` the battery (the criteria and the suite) takes the project's battery slot: a
  # builder's rehearsal of the same commands in another tree would share ports, databases and
  # caches with it. A slot that does not come free in time is a wall, not an attempt.
  defp run_criteria(task, opts) do
    with_battery(task, opts, fn -> checked(task, opts, true) end)
  end

  # The pass's whole sequence over the criteria; the suite is the only part the builder's
  # pre-check leaves out (R-Z48).
  defp checked(task, opts, suite?) do
    before = loose_paths(task)

    task
    |> criteria_run(suite?)
    |> screens_delivered(task)
    |> package_delivered(task)
    |> interface_gate(task, opts)
    |> tap(fn _ -> set_aside_by_products(task, before) end)
  end

  defp loose_paths(task) do
    case Git.uncommitted(task.project.path, Enum.map(task.areas, & &1.path)) do
      {:ok, loose} -> loose
      _ -> []
    end
  end

  # A file the criterion's own command rewrites inside the areas (a log, a port) is not the
  # builder's unfinished work: what became loose DURING the criteria goes to a named stash,
  # tracked and untracked, so the reviewer's `uncommitted_work` check sees only real work (R-Z39).
  # Nothing is deleted; a git failure only warns.
  defp set_aside_by_products(task, before) do
    root = task.project.path

    with fresh when fresh != [] <- loose_paths(task) -- before,
         name = "factory: #{task.code} criteria by-products",
         {:ok, %{code: 0}} <-
           Command.run(root, "git", ["stash", "push", "-u", "-m", name, "--" | fresh]) do
      Logger.info("queue: criteria by-products of #{task.code} set aside in \"#{name}\"")
    else
      [] ->
        :ok

      other ->
        Logger.warning(
          "queue: criteria by-products of #{task.code} not set aside: #{inspect(other)}"
        )
    end
  end

  # The corrective of the milestone's `gate:screens` (FAB-705.7) proves itself with that same
  # command, which exits 0 without writing the screens too: once it passed, the milestone's own
  # check of the files runs in the task's tree, and a name without its file fails the criterion
  # as a delivery, with the milestone's message.
  defp screens_delivered(results, task) do
    with {:corrective, roadmap, entry} <- Phases.screens_corrective(task),
         [_ | _] = names <- Gates.missing_screens(roadmap, entry, task.project.path) do
      Enum.map(results, &undelivered(&1, names))
    else
      _ -> results
    end
  end

  # The task that writes the delivery package (`DEPLOY.md` in its areas: nobody else does) is
  # held to the milestone's rule (`Delivery`) on the package files of its OWN areas, in its tree:
  # each problem is a failed implicit criterion. Software track only, as the milestone's check.
  defp package_delivered(results, task) do
    paths = Enum.map(task.areas, & &1.path)

    with true <- "DEPLOY.md" in paths,
         :software <- Tracks.for_domain(task.project.domain),
         {:failed, problems} <- Delivery.check(task.project.path, paths) do
      results ++ Enum.map(problems, &package_problem/1)
    else
      _ -> results
    end
  end

  defp package_problem(%{item: item, detail: detail}) do
    %{
      text: "the delivery package item `#{item}` is complete",
      command: "delivery package",
      state: :failed,
      refusal: nil,
      class: :delivery,
      rerun: false,
      implicit: true,
      output: detail,
      exit_status: 1,
      mirror: false
    }
  end

  defp undelivered(%{implicit: false, state: :passed} = result, names) do
    output = "#{result[:output] || ""}\n" <> Gates.undelivered_screens(names)
    Map.merge(result, %{state: :failed, class: :delivery, output: output})
  end

  defp undelivered(result, _names), do: result

  # A screen task also passes the interface gate (FAB-404.10): a blocking finding is one more
  # failed implicit criterion. Only the pattern detector runs here, over the task's screen files
  # (FAB-404.11): a finding of the whole rendered page has no owner at the task level, so the
  # page is the conception's and the milestone's. What the gate could not check rides the
  # cycle's note through the same `{:retried, note, results, opts}` the commit retry uses (the
  # worker only joins the note to the report); a task with no screen area, or the gate off, is
  # untouched.
  #
  # The exception is the corrective the milestone's interface gate gave birth to (FAB-705.6): it
  # IS the owner of the rendered page's findings, so it meets the rendered page too
  # (`corrective_page/2`). Any other task puts no app up because of the gate.
  defp interface_gate(results, task, opts) do
    [InterfaceGate.verify(task), corrective_page(task, opts), serve_proof(task, opts)]
    |> Enum.reject(&(&1 == :skip))
    |> Enum.reduce({results, []}, fn {gate, note}, {all, notes} ->
      {all ++ gate, notes ++ List.wrap(note)}
    end)
    |> case do
      {all, []} -> all
      {all, notes} -> {:retried, Enum.join(notes, "\n\n"), all, opts}
    end
  end

  # The milestone's same check (`Review.page_gate/4`) on the pages and widths of the roadmap's
  # `quality`, with the app of the `serve` stage up in the task's tree through the same
  # `Server.with_server/3` the `needs_app` criteria use, inside the battery slot already held.
  # No `serve` stage, a busy port, no browser or no `quality` is a note (the milestone checks
  # again); an app that does not start fails the criterion, as for a criterion that needs it.
  # Option `:interface_page` replaces the rendered-page half, as in the milestone (tests).
  defp corrective_page(task, opts) do
    with true <- InterfaceGate.enabled?(),
         {:corrective, quality} <- Phases.interface_corrective(task) do
      page_on_app(task, quality, opts)
    else
      _ -> :skip
    end
  end

  defp page_on_app(_task, nil, _opts),
    do: {[], InterfaceGate.page_note("the roadmap has no `quality` (pages and widths)")}

  defp page_on_app(task, quality, opts) do
    answered = :counters.new(1, [])
    page = Keyword.get(opts, :interface_page, &Page.run/3)

    counted = fn pages, root, page_opts ->
      answer = page.(pages, root, page_opts)
      if match?({:ok, _, _}, answer), do: :counters.add(answered, 1, 1)
      answer
    end

    run = fn
      nil -> :no_server
      server -> {:gate, Review.page_gate(task.project, server.url, quality, page: counted)}
    end

    case Server.with_server(
           task.project.path,
           run,
           Keyword.take(opts, [:probe_ms, :stop_wait_ms])
         ) do
      {:gate, gate} ->
        InterfaceGate.page_verdict(gate, :counters.get(answered, 1) > 0)

      :no_server ->
        {[],
         InterfaceGate.page_note("the project declares no serve stage in _management/ci.json")}

      {:failed, result} ->
        {[InterfaceGate.page_unstarted(result.output)], nil}

      {:inconclusive, result} ->
        {[], InterfaceGate.page_note(inconclusive_text(result))}
    end
  end

  # The task that has `ci.json` in its areas (the foundation, the correctives that receive it) and
  # whose tree declares a `serve` stage proves the app starts (R-Z35): the same
  # `Server.with_server/3`, in the slot already held. An app that exits before its port opens is
  # a failed implicit criterion; no stage, a busy port or a wait with no answer is a note
  # (R-Z3). Skipped when a `needs_app` criterion or `corrective_page/2` puts the app up anyway:
  # it goes up ONCE per pass. Software track only.
  defp serve_proof(task, opts) do
    with true <- Paths.ci() in Enum.map(task.areas, & &1.path),
         :software <- Tracks.for_domain(task.project.domain),
         false <- app_up_anyway?(task) do
      serve_verdict(task, opts)
    else
      _ -> :skip
    end
  end

  defp app_up_anyway?(task) do
    gates = gate_commands(task.project.path)

    Enum.any?(task.criteria, &(Map.get(&1, :needs_app, false) or runs_gate?(&1, gates))) or
      (InterfaceGate.enabled?() and
         match?({:corrective, %{}}, Phases.interface_corrective(task)))
  end

  defp serve_verdict(task, opts) do
    case Server.with_server(
           task.project.path,
           fn
             nil -> :no_server
             _server -> :answered
           end,
           Keyword.take(opts, [:probe_ms, :stop_wait_ms])
         ) do
      :answered -> {[], nil}
      :no_server -> {[], serve_note("the project declares no serve stage in #{Paths.ci()}")}
      {:failed, %{reason: :not_ready} = result} -> {[], serve_note(result.output)}
      {:failed, result} -> {[serve_unstarted(result.output)], nil}
      {:inconclusive, result} -> {[], serve_note(inconclusive_text(result))}
    end
  end

  defp serve_note(reason), do: "Serve stage: not proven (does not fail the task) — " <> reason

  defp serve_unstarted(output) do
    %{
      text: "the app of the serve stage starts and answers on its port",
      command: "the serve stage",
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

  defp inconclusive_text(%{refusal: refusal, command: command}) when not is_nil(refusal),
    do: "the serve command `#{command}` was refused: #{refusal}"

  defp inconclusive_text(result), do: result.output

  # Runs `fun` holding the project's battery slot (`:worktree` only; `:shared` runs it bare).
  @doc false
  def with_battery(task, opts, fun) do
    case battery_slot(opts) do
      nil ->
        fun.()

      slot ->
        case Battery.enter(task.project_id, slot) do
          :ok ->
            try do
              fun.()
            after
              Battery.leave(task.project_id, slot)
            end

          {:busy, reason} ->
            seconds = ProjectGate.retry_seconds()

            Logger.info(
              "queue: project #{task.project_id} battery busy (#{reason}); verifier of task #{task.id} waits #{seconds}s"
            )

            {:wall, seconds}
        end
    end
  end

  # The task's criteria without the suite, in the battery slot, through the pass's own checks:
  # `[]` when the slot is not free or anything raises (R-Z47). A gate note is not a red: the
  # results stand and the verifier checks again (R-Z48).
  @doc false
  def criteria_results(task, opts) do
    case with_battery(task, opts, fn -> checked(task, opts, false) end) do
      {:retried, _note, results, _opts} -> results
      results when is_list(results) -> results
      _ -> []
    end
  end

  # The criteria marked `needs_app` run with the app up, in the task's tree (R-E3e).
  defp criteria_run(task, suite?) do
    root = task.project.path
    gates = gate_commands(root)
    criteria = Enum.map(task.criteria, &mechanical_criterion(&1, gates))

    before =
      criteria
      |> Enum.flat_map(&named_files(&1.command))
      |> Enum.filter(&File.exists?(Path.join(root, &1)))

    criteria
    |> then(&if(suite?, do: Suite.append(&1, root, detect: false), else: &1))
    |> Server.run_criteria(root)
    |> Enum.map(&files_delivered(&1, root, before))
  end

  # A passed criterion whose command names a file that was in the tree neither before the command
  # ran nor after it (what the command creates exists after, what it removes existed before) was
  # run on nothing: some runners exit 0 on "no tests found" (R-Z36).
  # shortcut: a file the command creates and removes itself reads as not delivered; split read
  # from written in CriterionFiles when it happens.
  defp files_delivered(%{implicit: false, state: :passed} = result, root, before) do
    missing =
      result.command
      |> named_files()
      |> Enum.find(&(&1 not in before and not File.exists?(Path.join(root, &1))))

    if missing do
      output = "#{result[:output] || ""}\nthe file #{missing} this command runs was not delivered"
      Map.merge(result, %{state: :failed, class: :delivery, output: output})
    else
      result
    end
  end

  defp files_delivered(result, _root, _before), do: result

  defp named_files(command) when is_binary(command), do: CriterionFiles.files(command)
  defp named_files(_none), do: []

  # The commands of the `gate:*` stages of the tree's `ci.json`, when the tree also declares
  # `serve`: a criterion that runs one of them proves itself with the app up, whichever way the
  # task was born (R-Z46). No `serve`, no derivation: it runs as before.
  defp gate_commands(root) do
    with {:ok, _spec} <- Server.declared(root),
         %CiFile{} = ci <- CiFile.load(root) do
      for gate <- Gates.names(),
          command = get_in(CiFile.stage(ci, Gates.stage_name(gate)), ["command"]),
          is_binary(command) and command != "",
          do: command
    else
      _ -> []
    end
  end

  defp runs_gate?(%{command: command}, gates) when is_binary(command),
    do: Enum.any?(gates, &String.contains?(command, &1))

  defp runs_gate?(_criterion, _gates), do: false

  @doc false
  def mechanical_criterion(criterion, gates \\ []) do
    %{
      text: criterion.text,
      command: criterion.command,
      checked: false,
      implicit: false,
      needs_app: Map.get(criterion, :needs_app, false) or runs_gate?(criterion, gates)
    }
  end

  @doc false
  def battery_slot(opts) do
    if Workspace.isolation(opts) == :worktree and Keyword.get(opts, :gate) != false do
      %{server: Worker.gate_opts(opts), wait_ms: Keyword.get(opts, :battery_wait_ms)}
    end
  end
end
