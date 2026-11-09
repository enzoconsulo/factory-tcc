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
  phase), so it does not enter the `usages` table.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Catalog
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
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
  def closed_phases(%Task{code: code, project_id: project_id}) do
    from(p in Phase,
      join: m in Milestone,
      on: m.phase_id == p.id,
      where: p.project_id == ^project_id and m.task_code == ^code,
      distinct: p.id,
      order_by: p.id
    )
    |> Repo.all()
    |> Enum.filter(&phase_done?/1)
  end

  @doc """
  Is every task cited by the phase's milestones `done`? A phase that cites no task is never
  complete, and neither is one that cites a code the project does not have.
  """
  @spec phase_done?(Phase.t()) :: boolean()
  def phase_done?(%Phase{} = phase) do
    codes = cited_codes(phase)

    done =
      Repo.aggregate(
        from(t in Task,
          where: t.project_id == ^phase.project_id and t.code in ^codes and t.status == :done
        ),
        :count
      )

    codes != [] and done == length(codes)
  end

  @doc "The path of the report of a phase."
  @spec report_path(Project.t(), Phase.t()) :: Path.t()
  def report_path(%Project{path: root}, %Phase{version: version}) do
    slug = String.replace(version, ~r/[^A-Za-z0-9._-]+/, "-")
    Path.join([root, "_management", "security", "phase-#{slug}.md"])
  end

  @doc """
  Audits one phase: the finder, then the refuter, then the report.

  Returns `{:ok, result}`, `{:error, :already_audited}` when the phase has a report, or
  `{:error, {:provider, reason}}` / `{:error, {:unreadable, step}}`. When the finder finds
  nothing the refuter is not called. Options: `:needle` (the `Factory.Provider.Fake` needle,
  required in tests), `:model`, `:max_turns`.
  """
  @spec run(Project.t(), Phase.t(), keyword()) :: {:ok, result()} | {:error, term()}
  def run(%Project{} = project, %Phase{} = phase, opts \\ []) do
    path = report_path(project, phase)

    if File.exists?(path) do
      {:error, :already_audited}
    else
      scope = scope(phase)

      with {:ok, found} <- find(project, phase, scope, opts),
           {:ok, verdicts} <- refute(project, found, opts) do
        result = judge(phase, found, verdicts, path)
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

    with {:ok, response} <- chat(project, message, opts),
         {:ok, %{"findings" => list}} when is_list(list) <- decode(response, "findings") do
      {:ok, list |> Enum.map(&normalize/1) |> Enum.reject(&is_nil/1)}
    else
      {:error, {:provider, _reason}} = error -> error
      _other -> {:error, {:unreadable, :finder}}
    end
  end

  defp refute(_project, [], _opts), do: {:ok, %{}}

  defp refute(project, found, opts) do
    message = """
    Another auditor reported the findings below. Your job is to KNOCK EACH ONE DOWN: open the
    code, follow the path from the claimed entry point, and look for the check, the type, the
    confinement or the dead branch that makes it impossible. Refute a finding when you can
    point at that reason; keep it only when the path really holds.

    #{Jason.encode!(%{"findings" => found}, pretty: true)}

    Answer with ONE json block and nothing else, one verdict per finding id:

    {"verdicts": [{"id": "F1", "refuted": true, "reason": "..."}]}
    """

    with {:ok, response} <- chat(project, message, opts),
         {:ok, %{"verdicts" => list}} when is_list(list) <- decode(response, "verdicts") do
      {:ok, for(%{"id" => id} = verdict <- list, into: %{}, do: {to_string(id), verdict})}
    else
      {:error, {:provider, _reason}} = error -> error
      _other -> {:error, {:unreadable, :refuter}}
    end
  end

  # A finding with no verdict was not knocked down, so it survives.
  defp judge(phase, found, verdicts, path) do
    {refuted, survivors} =
      Enum.split_with(found, fn finding ->
        match?(%{"refuted" => true}, Map.get(verdicts, finding.id))
      end)

    %{
      phase: phase,
      found: found,
      survivors: survivors,
      refuted: Enum.map(refuted, &{&1, reason(Map.fetch!(verdicts, &1.id))}),
      path: path
    }
  end

  defp reason(%{"reason" => reason}) when is_binary(reason), do: reason
  defp reason(_verdict), do: "no reason given"

  defp chat(project, message, opts) do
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

    case Provider.chat(request, provider_opts) do
      {:ok, response} -> {:ok, response}
      {:error, reason} -> {:error, {:provider, reason}}
    end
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

  # The answer is the LAST json object that carries `key`: the model narrates between tool turns
  # (text blocks are joined), may fence the answer or not, and may mention braces in prose. A
  # single greedy fence regex broke on any of those (FAB-707.17).
  defp decode(%{blocks: blocks}, key) do
    text = blocks |> Enum.filter(&(&1[:type] == :text)) |> Enum.map_join("\n", & &1[:text])

    fenced = for [_all, body] <- Regex.scan(~r/```(?:json)?\s*(.*?)```/s, text), do: body

    candidates = [text | fenced] ++ Enum.flat_map([text | fenced], &json_objects/1)

    candidates
    |> Enum.map(&Jason.decode/1)
    |> Enum.filter(&match?({:ok, %{^key => _}}, &1))
    |> List.last()
    |> case do
      {:ok, map} -> {:ok, map}
      nil -> {:error, :not_json}
    end
  end

  # Every balanced `{...}` span of `text` (outermost only), ignoring braces inside strings.
  defp json_objects(text) do
    text |> String.graphemes() |> scan_objects({0, :code, []}, []) |> Enum.reverse()
  end

  # State: {depth, :code | :string | :escape, chars of the open object, reversed}.
  defp scan_objects([], _state, found), do: found

  defp scan_objects([ch | rest], state, found) do
    case step(ch, state) do
      {:done, json} -> scan_objects(rest, {0, :code, []}, [json | found])
      next -> scan_objects(rest, next, found)
    end
  end

  defp step("{", {0, _mode, _acc}), do: {1, :code, ["{"]}
  defp step(_ch, {0, _mode, _acc}), do: {0, :code, []}
  defp step(ch, {depth, :escape, acc}), do: {depth, :string, [ch | acc]}
  defp step(<<92>> = ch, {depth, :string, acc}), do: {depth, :escape, [ch | acc]}
  defp step(<<34>> = ch, {depth, :string, acc}), do: {depth, :code, [ch | acc]}
  defp step(ch, {depth, :string, acc}), do: {depth, :string, [ch | acc]}
  defp step(<<34>> = ch, {depth, :code, acc}), do: {depth, :string, [ch | acc]}
  defp step("{", {depth, :code, acc}), do: {depth + 1, :code, ["{" | acc]}
  defp step("}", {1, :code, acc}), do: {:done, IO.iodata_to_binary(Enum.reverse(["}" | acc]))}
  defp step("}", {depth, :code, acc}), do: {depth - 1, :code, ["}" | acc]}
  defp step(ch, {depth, :code, acc}), do: {depth, :code, [ch | acc]}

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

    ## Surviving findings

    #{render_survivors(result.survivors)}

    ## Refuted findings

    #{render_refuted(result.refuted)}
    """
  end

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
