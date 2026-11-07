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
  Judges the task from the mechanical-pass results.

  Never approves while a criterion WITH a command could not run (`:criterion_unrunnable`, checked
  first: reworking the delivery cannot fix it); fails when some criterion failed by DELIVERY;
  does not approve while an `:inconclusive` criterion is pending. Criteria without a command
  (`:not_run`, refusal `:no_command`) do not block approval here — the verifier judges them
  itself and reports them as `:inspected`.
  """
  @spec judge([Criteria.result()]) :: verdict()
  def judge(results) do
    reason =
      cond do
        Criteria.refused(results) != [] -> :criterion_unrunnable
        Criteria.failed?(results) -> :criterion_failed
        Criteria.inconclusive(results) != [] -> :no_proof
        true -> :approved
      end

    %{
      approved: reason == :approved,
      reason: reason,
      results: results,
      report: Criteria.report(results)
    }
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
    labels = labels_from_agent(reports)

    cond do
      Criteria.refused(mechanical_results) != [] ->
        generic_verdict(:criterion_unrunnable, mechanical_results, labels)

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

  # One `levels` item per criterion `text` — the same text the task declares.
  defp labels_from_agent(reports) do
    reports
    |> Enum.flat_map(&Map.get(&1, :levels, []))
    |> Map.new(&{Map.get(&1, "criterion"), &1})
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
