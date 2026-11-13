defmodule Factory.Gates.Verifier do
  @moduledoc """
  The first gate: **"does it work?"**, answered by executing the acceptance criteria.

  It receives the mechanical pass (`Factory.Criteria.run/3`) already done and handles what is
  left: the judgement criteria no command answers.

  The tool catalog gives this role no `write` or `edit` tool: a gate that can fix what it fails
  is no longer a gate. It runs on the cheap model on purpose, since verifying is mechanical; the
  reviewer reads the diff afterwards on the base model.

  Approval requires that NO criterion failed, and an `:inconclusive` criterion blocks approval:
  "I don't know" must never become "yes". A criterion whose COMMAND could not run (refused by
  the allowlist) is worse than inconclusive: no rerun and no rework can fix it, because the
  criterion belongs to the plan. It yields `:criterion_unrunnable`, which the worker turns into
  a direct block with a readable motive (see `unrunnable_motive/1`).

  On the generic track most criteria are inspected or judged and carry no command, so they
  would pass by omission. `judge_generic/3` requires the checker to label EVERY command-less
  criterion through `levels`, and only closes through `Factory.Criteria.ProofLevel.close/2`.
  """

  alias Factory.Criteria
  alias Factory.Criteria.ProofLevel
  alias Factory.Tools.Catalog

  @role "verifier"

  @typedoc "The gate's verdict."
  @type verdict :: %{
          approved: boolean(),
          reason:
            :approved
            | :criterion_failed
            | :criterion_unrunnable
            | :no_proof
            | :missing_label
            | :missing_rubric,
          results: [Criteria.result()],
          report: String.t()
        }

  @doc "This gate's role in the tool catalog."
  @spec role() :: String.t()
  def role, do: @role

  @doc "This role's tools. Never includes writing."
  @spec tools() :: {:ok, map()} | {:error, :unknown_role}
  def tools, do: Catalog.for_role(@role)

  @doc """
  Does this verification need a model session at all? Pure: the worker asks it right after the
  mechanical pass, BEFORE spending anything.

    * `mode == :always` — yes (the old behaviour, kept for comparison);
    * the machine already decided a rejection (a refused command, a failed one, an inconclusive
      one) — no, on both tracks: no label from an agent turns that into approval;
    * a criterion WITHOUT a command is left — yes, on both tracks: that is all the agent is for;
    * otherwise (every criterion has a command that passed) — no: the machine approves alone.
  """
  @spec agent_needed?(:software | :generic, [Criteria.result()], :always | :when_needed) ::
          boolean()
  def agent_needed?(_track, _results, :always), do: true

  def agent_needed?(_track, results, _mode) do
    cond do
      machine_rejected?(results) -> false
      Enum.any?(results, &is_nil(&1.command)) -> true
      true -> false
    end
  end

  defp machine_rejected?(results) do
    Criteria.refused(results) != [] or Criteria.failed?(results) or
      Criteria.inconclusive(results) != [] or
      Enum.any?(results, fn
        %{command: command, state: state} when is_binary(command) ->
          state not in [:passed, :failed]

        _result ->
          false
      end)
  end

  @doc """
  The `<mechanical-pass>` block appended to the END of the verifier's message, so the agent reads
  what already ran instead of running it again. The end keeps the cacheable prefix untouched.
  """
  @spec mechanical_block(String.t()) :: String.t()
  def mechanical_block(report), do: "<mechanical-pass>\n#{report}\n</mechanical-pass>"

  @doc """
  Judges the task from the mechanical-pass results.

  Never approves while a criterion WITH a command could not run (`:criterion_unrunnable`, checked
  first: reworking the delivery cannot fix it); fails when some criterion failed by DELIVERY;
  does not approve while an `:inconclusive` criterion is pending. Criteria without a command
  (`:not_run`, refusal `:no_command`) do not block approval here — the verifier judges them
  itself and reports them as `:inspected`.

  `reports` (the agent's `report_result` list) matters in one way only: a command-less criterion
  the agent labelled `"passed" => false` fails with `:criterion_failed`. An ABSENT label never
  rejects here (no failure by omission); the generic track is the one that demands labels.
  """
  @spec judge([Criteria.result()], [map()]) :: verdict()
  def judge(results, reports \\ []) do
    reason =
      cond do
        Criteria.refused(results) != [] ->
          :criterion_unrunnable

        Criteria.failed?(results) ->
          :criterion_failed

        any_failed_by_agent?(results, labels_from_agent(reports, results)) ->
          :criterion_failed

        Criteria.inconclusive(results) != [] ->
          :no_proof

        true ->
          :approved
      end

    %{
      approved: reason == :approved,
      reason: reason,
      results: results,
      report: Criteria.report(results)
    }
  end

  @doc """
  The `blocker` a verifier report declared (a criterion that cannot be proven as written), or
  `nil`. It is the verifier's way of saying the PLAN is wrong: only a blocker with no criterion
  failed by label reaches the planner (the worker decides, by the verdict).
  """
  @spec declared_blocker([map()]) :: String.t() | nil
  def declared_blocker(reports) do
    reports
    |> Enum.map(&Map.get(&1, :blocker))
    |> Enum.find_value(fn
      text when is_binary(text) -> blank_to_nil(String.trim(text))
      _other -> nil
    end)
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(text), do: text

  @doc "The readable motive for a verifier `blocker`: names it, and says whose defect it is."
  @spec unprovable_motive(String.t()) :: String.t()
  def unprovable_motive(blocker) do
    "the verifier could not prove a criterion as written: #{blocker} — the plan must fix the " <>
      "criteria; this is NOT a defect of the delivery"
  end

  @doc """
  The readable motive for blocking on `:criterion_unrunnable`, joined by `; `:
  `criterion command could not run: <cmd> (<reason>)`.
  """
  @spec unrunnable_motive([Criteria.result()]) :: String.t()
  def unrunnable_motive(results) do
    results
    |> Criteria.refused()
    |> Enum.map_join("; ", fn r ->
      "criterion command could not run: #{r.command} (#{r.refusal})"
    end)
  end

  @doc """
  The readable motive for a `:no_proof` verdict that is not the delivery's fault, naming the
  commands and the class (`:broken_tool` or `:environment`). It says in plain words that it is
  NOT a defect of the delivery; for a broken tool it carries the phrase the worker looks for to
  send the task down the plan-defect road.
  """
  @spec no_proof_motive([Criteria.result()], :broken_tool | :environment) :: String.t()
  def no_proof_motive(results, class) do
    commands =
      results
      |> Criteria.inconclusive()
      |> Enum.filter(&(&1.class == class))
      |> Enum.map_join("; ", &"`#{&1.command}`")

    case class do
      :broken_tool ->
        "no proof: the command could not evaluate anything (#{commands}) — the criterion " <>
          "needs fixing; this is NOT a defect of the delivery" <>
          suite_among_broken(results) <> broken_outputs(results)

      :environment ->
        "no proof: the machine got in the way of #{commands} (environment: timeout, locked " <>
          "file or exhausted resource) in 3 runs in a row; this is NOT a defect of the delivery"
    end
  end

  @doc """
  Are the project's suite (the implicit criterion) the ONLY broken commands of the pass? Then the
  defect is not the plan's: it belongs to whoever wrote the suite's command (FAB-405.5).
  """
  @spec only_suite_broken?([Criteria.result()]) :: boolean()
  def only_suite_broken?(results) do
    case Criteria.broken_criteria(results) do
      [] -> false
      broken -> Enum.all?(broken, &Map.get(&1, :implicit, false))
    end
  end

  @doc """
  The note a task that OWNS a file defining the suite (`files`) receives when that suite proved
  nothing: fixing it is part of its delivery. Goes after the pass report, which has the output.
  """
  @spec suite_owner_note([Criteria.result()], [String.t()]) :: String.t()
  def suite_owner_note(results, files) do
    "Note: the project's suite (#{suite_commands(results)}) did not run any test, and a file " <>
      "that defines it is in this task's areas (#{quoted(files)}): fixing it is part of the " <>
      "delivery. Run the suite's command yourself before finishing."
  end

  @doc """
  The motive for blocking a task whose suite proved nothing when NO open task owns the files
  that define it (`files`): no rework of this task and no replan fixes it, a corrective task
  must. Names the command and the files, and carries the tail of the output.
  """
  @spec suite_orphan_motive([Criteria.result()], [String.t()]) :: String.t()
  def suite_orphan_motive(results, files) do
    "no proof: the project's suite (#{suite_commands(results)}) did not run any test, and no " <>
      "open task owns the files that define it (#{quoted(files)}); this is NOT a defect of " <>
      "this task's delivery, and replanning it would not fix the suite: a corrective task " <>
      "must fix those files" <> broken_outputs(results)
  end

  defp suite_commands(results) do
    results
    |> Criteria.broken_criteria()
    |> Enum.filter(&Map.get(&1, :implicit, false))
    |> Enum.map_join("; ", &"`#{&1.command}`")
  end

  defp quoted(files), do: Enum.map_join(files, ", ", &"`#{&1}`")

  # The planner reads the motive alone: it must know which broken command is the project's suite
  # (not a criterion of this task, so it is not in the task's list).
  defp suite_among_broken(results) do
    case suite_commands(results) do
      "" ->
        ""

      commands ->
        " — #{commands} is the project's suite (declared in `_management/ci.json`), not a " <>
          "criterion of this task"
    end
  end

  @output_head_lines 8
  @output_tail_lines 20

  # The head and the tail of each broken command's output: a runner says why it ran nothing at
  # one end or the other (Node throws on the first line and sums up on the last).
  defp broken_outputs(results) do
    results
    |> Criteria.broken_criteria()
    |> Enum.reject(&(Map.get(&1, :output, "") in ["", nil]))
    |> Enum.map_join("", fn result ->
      "\n\nOutput of `#{result.command}`:\n```\n#{head_and_tail(result.output)}\n```"
    end)
  end

  defp head_and_tail(output) do
    lines = output |> String.split(~r/\r?\n/) |> Enum.reject(&(String.trim(&1) == ""))

    if length(lines) <= @output_head_lines + @output_tail_lines do
      Enum.join(lines, "\n")
    else
      Enum.join(
        Enum.take(lines, @output_head_lines) ++ ["[...]"] ++ Enum.take(lines, -@output_tail_lines),
        "\n"
      )
    end
  end

  @doc """
  The readable motive for `:missing_rubric`: judged criteria with no `## Rubric` to judge them
  against. A defect of the plan.
  """
  @spec missing_rubric_motive([Criteria.result()]) :: String.t()
  def missing_rubric_motive(results) do
    texts =
      results
      |> Enum.filter(&is_nil(&1.command))
      |> Enum.map_join("; ", & &1.text)

    "no rubric: the judged criteria (#{texts}) have no `## Rubric` with binary items in the " <>
      "task; the plan must declare one — this is NOT a defect of the delivery"
  end

  @doc """
  Judges the task on the GENERIC track: merges the mechanical pass with the `levels` the
  checker reported (via `report_result`) and approves only when `ProofLevel.close/2` closes.

  A criterion WITH a command keeps the machine's level (`:executed`) only if the command ran and
  gave a verdict (`:passed`/`:failed`); the agent never overrides it. A command that was
  inconclusive or refused by the allowlist proved nothing, so the whole task is not approved
  (`:no_proof`). A criterion WITHOUT a command takes the level of the `levels` item with the
  SAME `criterion` text; with no matching item its level is `nil` and the gate fails with
  `:missing_label`.

  `reports` is the raw list from `Factory.Tools.ReportResult.reports/1`; only each report's
  `levels` matter here.
  """
  @spec judge_generic([Criteria.result()], [map()], String.t()) :: verdict()
  def judge_generic(mechanical_results, reports, task_text) do
    labels = labels_from_agent(reports, mechanical_results)

    cond do
      Criteria.refused(mechanical_results) != [] ->
        generic_verdict(:criterion_unrunnable, mechanical_results, labels)

      # The machine already rejected: its motive wins over a label the agent may not even have
      # been asked for (`agent_needed?/3` skips the session in this case).
      Criteria.failed?(mechanical_results) and not no_mechanical_proof?(mechanical_results) ->
        generic_verdict(:criterion_failed, mechanical_results, labels)

      no_mechanical_proof?(mechanical_results) ->
        generic_verdict(:no_proof, mechanical_results, labels)

      true ->
        close_by_level(mechanical_results, labels, task_text)
    end
  end

  defp close_by_level(mechanical_results, labels, task_text) do
    evaluations =
      Enum.map(mechanical_results, fn result ->
        %{text: result.text, level: evaluation_level(result, labels)}
      end)

    case ProofLevel.close(evaluations, task_text) do
      {:error, {:missing_label, _}} ->
        generic_verdict(:missing_label, mechanical_results, labels)

      {:error, {:missing_rubric, _}} ->
        generic_verdict(:missing_rubric, mechanical_results, labels)

      {:ok, _evaluations} ->
        verdict_from_results(mechanical_results, labels)
    end
  end

  defp verdict_from_results(mechanical_results, labels) do
    if Criteria.failed?(mechanical_results) or
         any_failed_by_agent?(mechanical_results, labels) do
      generic_verdict(:criterion_failed, mechanical_results, labels)
    else
      generic_verdict(:approved, mechanical_results, labels)
    end
  end

  # A criterion with a command that confirmed nothing (inconclusive, or refused by the
  # allowlist) must never reach `evaluation_level/2` as `:executed`: that would turn "the
  # command did not answer" into positive proof, the invariant `judge/1` also protects.
  defp no_mechanical_proof?(mechanical_results) do
    Enum.any?(mechanical_results, fn
      %{command: command, state: state} when is_binary(command) ->
        state not in [:passed, :failed]

      _result ->
        false
    end)
  end

  # Which `levels` item belongs to which command-less criterion, keyed by the criterion's own
  # `text` (what every later lookup uses). The checker echoes the text from memory, so an exact
  # match is only the first try:
  #
  # 1. exact text;
  # 2. normalized text (lowercase, collapsed spaces, no quotes, no final punctuation);
  # 3. by order, ONLY when the items nobody claimed are exactly as many as the criteria still
  #    unlabelled — then the pairing is unambiguous — and each pair shares at least one word of
  #    four letters or more (a stray item with no kinship never lends its verdict). Otherwise
  #    the criterion stays without a label (`:missing_label`): a guess here could approve a
  #    criterion nobody checked.
  defp labels_from_agent(reports, results) do
    items = Enum.flat_map(reports, &Map.get(&1, :levels, []))
    texts = results |> Enum.reject(& &1.command) |> Enum.map(& &1.text) |> Enum.uniq()

    exact =
      for text <- texts, item <- [find_item(items, text, & &1)], item, into: %{}, do: {text, item}

    by_name =
      Enum.reduce(texts -- Map.keys(exact), exact, fn text, found ->
        case find_item(items -- Map.values(found), text, &normalize/1) do
          nil -> found
          item -> Map.put(found, text, item)
        end
      end)

    pair_by_order(by_name, texts, items, results)
  end

  defp find_item(items, text, normalizer) do
    wanted = normalizer.(text)
    Enum.find(items, &(normalizer.(Map.get(&1, "criterion")) == wanted))
  end

  defp pair_by_order(found, texts, items, results) do
    unlabelled = texts -- Map.keys(found)
    claimed_elsewhere = results |> Enum.map(&normalize(&1.text)) |> MapSet.new()

    unowned =
      Enum.reject(items, fn item ->
        item in Map.values(found) or normalize(Map.get(item, "criterion")) in claimed_elsewhere
      end)

    if unlabelled != [] and length(unowned) == length(unlabelled) do
      unlabelled
      |> Enum.zip(unowned)
      |> Enum.filter(fn {text, item} -> kin?(text, Map.get(item, "criterion")) end)
      |> Enum.into(found)
    else
      found
    end
  end

  # Do the two texts share a normalized word of four letters or more? Numbers never count.
  defp kin?(text, criterion) do
    not MapSet.disjoint?(words(text), words(criterion))
  end

  defp words(text) do
    ~r/\p{L}{4,}/u
    |> Regex.scan(normalize(text) || "")
    |> List.flatten()
    |> MapSet.new()
  end

  @quotes ~r/["'\x{2018}\x{2019}\x{201C}\x{201D}]/u

  defp normalize(nil), do: nil

  defp normalize(text) do
    text
    |> to_string()
    |> String.downcase()
    |> String.replace(@quotes, "")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.replace(~r/[.!?;:,\s]+$/u, "")
  end

  defp evaluation_level(%{command: command}, _labels) when is_binary(command), do: :executed

  defp evaluation_level(result, labels) do
    case Map.get(labels, result.text) do
      nil -> nil
      item -> reported_level(Map.get(item, "level"))
    end
  end

  defp reported_level("inspected"), do: :inspected
  defp reported_level("judged"), do: :judged
  defp reported_level(_other), do: nil

  defp any_failed_by_agent?(mechanical_results, labels) do
    mechanical_results
    |> Enum.filter(&(&1.command == nil))
    |> Enum.any?(fn result ->
      case Map.get(labels, result.text) do
        nil -> false
        item -> Map.get(item, "passed") == false
      end
    end)
  end

  defp generic_verdict(reason, mechanical_results, labels) do
    %{
      approved: reason == :approved,
      reason: reason,
      results: mechanical_results,
      report: generic_report(mechanical_results, labels)
    }
  end

  # Only the `:inspected` level needs the result adjusted, so `Criteria.report/1` prints its
  # `[inspected]` label; a `:judged` criterion already arrives as `:not_run`, which the report
  # counts as judged.
  defp generic_report(mechanical_results, labels) do
    mechanical_results
    |> Enum.map(&merge_with_label(&1, labels))
    |> Criteria.report()
  end

  defp merge_with_label(%{command: command} = result, _labels) when is_binary(command), do: result

  defp merge_with_label(result, labels) do
    with item when not is_nil(item) <- Map.get(labels, result.text),
         :inspected <- reported_level(Map.get(item, "level")) do
      %{result | state: :inspected, output: to_string(Map.get(item, "evidence", ""))}
    else
      _ -> result
    end
  end

  @doc """
  What the verifier needs to see: the task text and the ready mechanical-pass report. The diff,
  history and sources are deliberately left out — reading code is the other gate's question.
  """
  @spec context(String.t(), String.t()) :: %{role: String.t(), blocks: [{atom(), String.t()}]}
  def context(task_text, mechanical_report) do
    %{
      role: @role,
      blocks: [
        {:task, task_text},
        {:mechanical_pass, mechanical_report}
      ]
    }
  end
end
