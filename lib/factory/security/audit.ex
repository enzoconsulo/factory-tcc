defmodule Factory.Security.Audit do
  @moduledoc """
  The security audit at a PHASE MILESTONE (Plus FAB-707.9): one pass FINDS problems, a second
  pass tries to REFUTE each one, and only the finding the second pass did not knock down
  survives into the report.

  It runs once per phase of the plan, when the last task the phase's milestones cite reaches
  `done`; never per task and never inside the verifier (which is mechanical and needs a quiet
  project).

  ## Trigger

  The phases and milestones it reads are written by the planner (`phases` in the plan JSON,
  see `Factory.Planner`), in the same transaction as the tasks.

  `maybe_enqueue/2` is called by `Factory.Queue.Worker` right after a task reaches `done`. It
  looks for the phases whose milestones cite that task's `code`, keeps those whose cited tasks
  are ALL `done` (and that cite at least one), and inserts one `Factory.Security.Audit.Worker`
  job per phase. The job is unique per `{project_id, phase_id}` across EVERY state, so a second
  completion (or a re-run of the trigger) does not duplicate it. The call only writes a job
  row, so it does not block the pipeline.

  Turn it off with `config :factory, :security_audit, enabled: false`; the option
  `enabled:` of `maybe_enqueue/2` overrides the config (used by tests).

  ## Where the result lives

  A markdown report at `<project.path>/_management/security/phase-<version>.md`, written
  atomically. Its existence is also the second idempotence guard: `run/3` refuses to audit a
  phase that already has a report. There is no database table and no panel section on purpose:
  the report is a file in the generated project, next to its plan, and that is the minimum
  that is consultable.

  The spend of the two provider calls is not attached to any task (an audit belongs to a
  phase), so it does not enter the `usages` table: each call is kept as a
  `Factory.Projects.PlanningRun` row (the project-level spend that has no task to sit on), which
  `Factory.Autopilot.History.planning_spent/1` adds to the autopilot's ceiling.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Catalog
  alias Factory.Cost.Usage, as: CostUsage
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Projects.PlanningRun
  alias Factory.Projects.Project
  alias Factory.Provider
  alias Factory.Provider.Block
  alias Factory.Provider.Request
  alias Factory.Repo
  alias Factory.Security.Audit.Worker
  alias Factory.Tasks.Task
  alias Factory.Tools.Catalog, as: ToolCatalog

  @entry_id "security-audit"
  @role "reviewer"
  @model "sonnet-5"
  @max_turns 30

  @typedoc "A finding that names where it is and how an attacker reaches it."
  @type finding :: %{
          id: String.t(),
          class: String.t(),
          title: String.t(),
          file: String.t(),
          line: integer() | String.t(),
          entry_point: String.t(),
          evidence: String.t()
        }

  @typedoc "The outcome of one audit."
  @type result :: %{
          phase: Phase.t(),
          found: [finding()],
          survivors: [finding()],
          refuted: [{finding(), String.t()}],
          note: String.t() | nil,
          path: Path.t()
        }

  @doc "Is the audit on? `opts[:enabled]` wins over `config :factory, :security_audit`."
  @spec enabled?(keyword()) :: boolean()
  def enabled?(opts \\ []) do
    case Keyword.fetch(opts, :enabled) do
      {:ok, value} ->
        value == true

      :error ->
        :factory |> Application.get_env(:security_audit, []) |> Keyword.get(:enabled, true)
    end
  end

  @doc """
  The trigger. Enqueues the audit of every phase that `task`'s completion has just closed.
  Returns `{:ok, new_jobs}` (0 when nothing closed, or when the job already existed) or
  `:disabled`. Options: `:enabled`, `:oban` (the Oban instance).
  """
  @spec maybe_enqueue(Task.t(), keyword()) :: {:ok, non_neg_integer()} | :disabled
  def maybe_enqueue(%Task{} = task, opts \\ []) do
    if enabled?(opts) do
      oban = Keyword.get(opts, :oban, Oban)

      new_jobs =
        task
        |> closed_phases()
        |> Enum.map(&Oban.insert(oban, Worker.new_job(&1)))
        |> Enum.count(&match?({:ok, %Oban.Job{conflict?: false}}, &1))

      {:ok, new_jobs}
    else
      :disabled
    end
  end

  @doc "The phases of the task's project whose milestones cite `task.code` and are all done."
  @spec closed_phases(Task.t()) :: [Phase.t()]
  def closed_phases(%Task{project_id: project_id} = task) do
    # A substitute of a replanned task closes the phase that cites the ORIGINAL's code.
    codes = lineage_codes(task)

    from(p in Phase,
      join: m in Milestone,
      on: m.phase_id == p.id,
      where: p.project_id == ^project_id and m.task_code in ^codes,
      distinct: p.id,
      order_by: p.id
    )
    |> Repo.all()
    |> Enum.filter(&phase_done?/1)
  end

  # The task's own code and the code of every ancestor it was replanned from.
  defp lineage_codes(%Task{} = task), do: lineage_codes(task, [task.code], MapSet.new([task.id]))

  defp lineage_codes(%Task{replanned_from_id: nil}, codes, _seen), do: codes

  defp lineage_codes(%Task{replanned_from_id: parent_id}, codes, seen) do
    with false <- MapSet.member?(seen, parent_id),
         %Task{} = parent <- Repo.get(Task, parent_id) do
      lineage_codes(parent, [parent.code | codes], MapSet.put(seen, parent_id))
    else
      _ -> codes
    end
  end

  @doc """
  Is every task cited by the phase's milestones finished? A cited code counts as finished when
  its task is `done`, or when it was `cancelled` by a replan and ALL its substitutes
  (`replanned_from_id`, any generation) are finished by this same rule. A phase that cites no
  task is never complete, and neither is one that cites a code the project does not have.
  """
  @spec phase_done?(Phase.t()) :: boolean()
  def phase_done?(%Phase{} = phase) do
    codes = cited_codes(phase)

    tasks =
      Repo.all(
        from(t in Task,
          where: t.project_id == ^phase.project_id,
          select: %{
            id: t.id,
            code: t.code,
            status: t.status,
            replanned_from_id: t.replanned_from_id
          }
        )
      )

    by_code = Enum.group_by(tasks, & &1.code)
    children = Enum.group_by(tasks, & &1.replanned_from_id)

    codes != [] and
      Enum.all?(codes, fn code ->
        case Map.get(by_code, code, []) do
          [] -> false
          found -> Enum.all?(found, &finished?(&1, children, []))
        end
      end)
  end

  defp finished?(%{status: :done}, _children, _seen), do: true

  defp finished?(%{status: :cancelled, id: id}, children, seen) do
    subs = Map.get(children, id, [])

    id not in seen and subs != [] and
      Enum.all?(subs, &finished?(&1, children, [id | seen]))
  end

  defp finished?(_task, _children, _seen), do: false

  @doc "The path of the report of a phase."
  @spec report_path(Project.t(), Phase.t()) :: Path.t()
  def report_path(%Project{} = project, %Phase{} = phase), do: base_path(project, phase) <> ".md"

  @doc """
  Where the raw answer of a step (`"finder"` or `"refuter"`) is kept when it could not be read,
  next to the report: `phase-<version>-raw-<step>.txt` (the pattern the conception uses).
  """
  @spec raw_path(Project.t(), Phase.t(), String.t()) :: Path.t()
  def raw_path(%Project{} = project, %Phase{} = phase, step),
    do: base_path(project, phase) <> "-raw-#{step}.txt"

  defp base_path(%Project{path: root}, %Phase{version: version}) do
    slug = String.replace(version, ~r/[^A-Za-z0-9._-]+/, "-")
    Path.join([root, "_management", "security", "phase-#{slug}"])
  end

  @doc """
  Audits one phase: the finder, then the refuter, then the report.

  Returns `{:ok, result}`, `{:error, :already_audited}` when the phase has a report, or
  `{:error, {:provider, reason}}` / `{:error, {:unreadable, :finder, raw_path}}`, where
  `raw_path` is the file that keeps the finder's answer. An unreadable refuter answer is not an
  error: every finding survives and the report says so. The raw answer of an unreadable step is
  kept next to the report (`raw_path/3`; a retry writes `-2.txt`, `-3.txt`, ... instead of
  overwriting it), followed by a `--- factory:` footer with the stop reason, the block count
  and the final text when the text alone does not explain it. When the finder finds nothing the
  refuter is not called. Options: `:needle` (the `Factory.Provider.Fake` needle, required in
  tests), `:model`, `:max_turns`.
  """
  @spec run(Project.t(), Phase.t(), keyword()) ::
          {:ok, result()}
          | {:error, :already_audited | {:provider, term()} | {:unreadable, :finder, Path.t()}}
  def run(%Project{} = project, %Phase{} = phase, opts \\ []) do
    path = report_path(project, phase)

    if File.exists?(path) do
      {:error, :already_audited}
    else
      scope = scope(phase)

      with {:ok, found} <- find(project, phase, scope, opts),
           {:ok, verdicts, note} <- refute(project, phase, found, opts) do
        result = judge(phase, found, verdicts, path, note)
        write_report(result, scope)
        {:ok, result}
      end
    end
  end

  # --- the two passes ---------------------------------------------------------------------

  defp find(project, phase, scope, opts) do
    message = """
    Audit the code delivered by phase #{phase.version}#{title_suffix(phase)}.

    Tasks of the phase and the files they touched:
    #{scope_text(scope)}

    Report only findings that follow the doctrine: file, line and a controllable entry point.
    Answer with ONE json block and nothing else:

    {"findings": [{"id": "F1", "class": "injection|authz|secrets|path-traversal|ssrf|deserialization|command-exec",
     "title": "...", "file": "path", "line": 12, "entry_point": "...", "evidence": "..."}]}

    No findings is a valid answer: {"findings": []}.
    """

    with {:ok, response} <- chat(project, phase, "finder", message, opts) do
      case decode(response, "findings") do
        {:ok, %{"findings" => list}} when is_list(list) ->
          {:ok, list |> Enum.map(&normalize/1) |> Enum.reject(&is_nil/1)}

        _other ->
          {:error, {:unreadable, :finder, keep_raw(project, phase, :finder, response)}}
      end
    end
  end

  # Keeps what the model said, so the next occurrence can be diagnosed (`raw_path/3`), and
  # returns the path it wrote. An Oban retry runs the step again: its answer goes to
  # `...-raw-<step>-2.txt`, `-3`, ..., so the first one is never overwritten.
  defp keep_raw(project, phase, step, response) do
    path = raw_path(project, phase, Atom.to_string(step))
    File.mkdir_p!(Path.dirname(path))
    write_new(path, answer_text(response), 1)
  end

  # `:exclusive` makes "does it exist?" and "write it" one step, so two runs cannot share a name.
  defp write_new(base, content, n) do
    path = if n == 1, do: base, else: String.replace_suffix(base, ".txt", "-#{n}.txt")

    case File.write(path, content, [:exclusive]) do
      :ok -> path
      {:error, :eexist} -> write_new(base, content, n + 1)
      {:error, reason} -> raise File.Error, reason: reason, action: "write to file", path: path
    end
  end

  # The text blocks, as before; plus a footer when the text alone would not tell "the model did
  # not answer json" from "the model never got to answer" (FAB-707.25).
  defp answer_text(%{blocks: blocks} = response) do
    text =
      blocks
      |> Enum.filter(&(&1[:type] == :text))
      |> Enum.map_join("\n", & &1[:text])

    stop_reason = Map.get(response, :stop_reason, :end_turn)
    final_text = Map.get(response, :final_text)

    if stop_reason != :end_turn or text == "" or (final_text != nil and final_text != text) do
      text <> diagnosis(stop_reason, blocks, final_text)
    else
      text
    end
  end

  defp diagnosis(stop_reason, blocks, final_text) do
    counts =
      blocks
      |> Enum.frequencies_by(&to_string(&1[:type]))
      |> Enum.sort()
      |> Enum.map_join(",", fn {type, n} -> "#{type}:#{n}" end)

    "\n\n--- factory: stop_reason=#{stop_reason} · blocks=#{counts} · " <>
      "final_text=#{final_text || "nil"}"
  end

  defp refute(_project, _phase, [], _opts), do: {:ok, %{}, nil}

  defp refute(project, phase, found, opts) do
    message = """
    Another auditor reported the findings below. Your job is to KNOCK EACH ONE DOWN: open the
    code, follow the path from the claimed entry point, and look for the check, the type, the
    confinement or the dead branch that makes it impossible. Refute a finding when you can
    point at that reason; keep it only when the path really holds.

    #{Jason.encode!(%{"findings" => found}, pretty: true)}

    Answer with ONE json block and nothing else, one verdict per finding id:

    {"verdicts": [{"id": "F1", "refuted": true, "reason": "..."}]}
    """

    with {:ok, response} <- chat(project, phase, "refuter", message, opts) do
      case decode(response, "verdicts") do
        {:ok, %{"verdicts" => list}} when is_list(list) ->
          {:ok, verdicts_by_id(list), nil}

        _other ->
          {:ok, %{}, refuter_unreadable(project, phase, response)}
      end
    end
  end

  defp verdicts_by_id(list),
    do: for(%{"id" => id} = verdict <- list, into: %{}, do: {to_string(id), verdict})

  # The finder's work is paid for: a finding with no verdict survives (see `judge/5`), so the
  # audit finishes with all of them listed instead of failing and re-running the finder.
  defp refuter_unreadable(project, phase, response) do
    path = keep_raw(project, phase, :refuter, response)

    "The refuter answer was unreadable, so no finding was knocked down and all of them are " <>
      "listed as surviving. Raw answer: `#{Path.basename(path)}`."
  end

  # A finding with no verdict was not knocked down, so it survives.
  defp judge(phase, found, verdicts, path, note) do
    {refuted, survivors} =
      Enum.split_with(found, fn finding ->
        match?(%{"refuted" => true}, Map.get(verdicts, finding.id))
      end)

    %{
      phase: phase,
      found: found,
      survivors: survivors,
      refuted: Enum.map(refuted, &{&1, reason(Map.fetch!(verdicts, &1.id))}),
      note: note,
      path: path
    }
  end

  defp reason(%{"reason" => reason}) when is_binary(reason), do: reason
  defp reason(_verdict), do: "no reason given"

  defp chat(project, phase, step, message, opts) do
    request = %Request{
      model: Keyword.get(opts, :model, @model),
      role: @role,
      prefix: prefix(),
      messages: [%{role: :user, content: message}],
      tools: Map.keys(tools()),
      max_turns: Keyword.get(opts, :max_turns, @max_turns)
    }

    provider_opts =
      opts |> Keyword.take([:needle, :root]) |> Keyword.put_new(:root, project.path)

    case Provider.chat_paid(request, provider_opts) do
      {:ok, response} ->
        record_spend(project, phase, step, request.model, response)
        {:ok, response}

      # A session that hit the quota wall (or was cut) was paid for all the same.
      {:error, {:with_usage, reason, usage}} ->
        record_spend(project, phase, step, request.model, %{usage: usage})
        {:error, {:provider, reason}}

      {:error, reason} ->
        {:error, {:provider, reason}}
    end
  end

  # The audit belongs to a phase, not to a task, so its paid call is a project-level row that
  # the autopilot's ceiling already reads (`Autopilot.History.planning_spent/1`).
  defp record_spend(project, phase, step, model, response) do
    {:ok, record} = CostUsage.to_record(model, response.usage, dispatch_id: 0, turn: 1)

    _ =
      %PlanningRun{}
      |> PlanningRun.changeset(%{
        project_id: project.id,
        reason: "security audit, phase #{phase.version}, #{step}",
        model: model,
        responses: 1,
        cost_usd: record.cost_usd
      })
      |> Repo.insert()

    :ok
  end

  defp tools do
    case ToolCatalog.for_role(@role) do
      {:ok, tools} -> tools
      {:error, _reason} -> %{}
    end
  end

  # The doctrine is the catalog entry, read from the same directory the planner reads.
  defp prefix do
    directory = Application.app_dir(:factory, "priv/specialists")

    body =
      case Catalog.get(@entry_id, directory: directory) do
        %{body: body} -> body
        nil -> ""
      end

    text =
      "You audit the security of finished code. You only READ; you never edit.\n\n" <>
        "<specialist>\n" <> body <> "\n</specialist>"

    [%Block{text: text, cache_breakpoint: true}]
  end

  # --- reading the answers ----------------------------------------------------------------

  # The answer is the LAST json object that carries `key`; the extraction is shared with the
  # conception (`Factory.JsonAnswer`, FAB-707.17 / FAB-407.4).
  defp decode(%{blocks: blocks}, key) do
    blocks
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", & &1[:text])
    |> Factory.JsonAnswer.decode(key)
  end

  # A finding that does not name file, line and entry point is not a finding (doctrine).
  defp normalize(%{} = raw) do
    finding = %{
      id: to_string(raw["id"] || ""),
      class: to_string(raw["class"] || "unspecified"),
      title: to_string(raw["title"] || ""),
      file: to_string(raw["file"] || ""),
      line: raw["line"],
      entry_point: to_string(raw["entry_point"] || ""),
      evidence: to_string(raw["evidence"] || "")
    }

    if complete?(finding), do: finding, else: nil
  end

  defp normalize(_other), do: nil

  defp complete?(finding) do
    finding.id != "" and finding.file != "" and finding.entry_point != "" and
      not is_nil(finding.line)
  end

  # --- scope and report -------------------------------------------------------------------

  defp cited_codes(phase) do
    Repo.all(
      from(m in Milestone,
        where: m.phase_id == ^phase.id and not is_nil(m.task_code) and m.task_code != "",
        distinct: true,
        select: m.task_code
      )
    )
  end

  defp scope(phase) do
    codes = cited_codes(phase)

    Repo.all(
      from(t in Task,
        where: t.project_id == ^phase.project_id and t.code in ^codes,
        order_by: t.code,
        preload: [:areas]
      )
    )
  end

  defp scope_text(tasks) do
    Enum.map_join(tasks, "\n", fn task ->
      "- #{task.code} #{task.title}: " <> Enum.map_join(task.areas, ", ", & &1.path)
    end)
  end

  defp title_suffix(%Phase{title: title}) when title in [nil, ""], do: ""
  defp title_suffix(%Phase{title: title}), do: " (#{title})"

  defp write_report(result, scope) do
    File.mkdir_p!(Path.dirname(result.path))
    temporary = result.path <> ".tmp"
    File.write!(temporary, render(result, scope))
    File.rename!(temporary, result.path)
  end

  defp render(result, scope) do
    phase = result.phase
    at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    """
    # Security audit - phase #{phase.version}#{title_suffix(phase)}

    - Audited at: #{at}
    - Tasks in scope: #{Enum.map_join(scope, ", ", & &1.code)}
    - Found by the finder: #{length(result.found)}
    - Refuted by the second pass: #{length(result.refuted)}
    - Surviving findings: #{length(result.survivors)}
    #{render_note(result.note)}
    ## Surviving findings

    #{render_survivors(result.survivors)}

    ## Refuted findings

    #{render_refuted(result.refuted)}
    """
  end

  defp render_note(nil), do: ""
  defp render_note(note), do: "- Note: #{note}
"

  defp render_survivors([]), do: "None."

  defp render_survivors(findings) do
    Enum.map_join(findings, "\n\n", fn finding ->
      "### #{finding.id} - #{finding.title} (#{finding.class})\n\n" <>
        "- Where: `#{finding.file}:#{finding.line}`\n" <>
        "- Entry point: #{finding.entry_point}\n" <>
        "- Evidence: #{finding.evidence}"
    end)
  end

  defp render_refuted([]), do: "None."

  defp render_refuted(pairs) do
    Enum.map_join(pairs, "\n", fn {finding, reason} ->
      "- #{finding.id} - #{finding.title} (`#{finding.file}:#{finding.line}`): #{reason}"
    end)
  end
end
