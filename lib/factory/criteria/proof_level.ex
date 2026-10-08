defmodule Factory.Criteria.ProofLevel do
  @moduledoc """
  The proof ladder and its MANDATORY label: the verifier cannot close without labelling every
  criterion.

  Three levels (`Factory.Tasks.Criterion.levels/0`): `:executed` (a command decides),
  `:inspected` (someone opens the artifact and states facts) and `:judged` (a rubric, only when
  the first two are genuinely impossible).

  The label is mandatory because a verifier that does not know how to prove a criterion would
  otherwise silently skip it. `:judged` requires a rubric of binary items in the task, so the
  judgement can be audited. `judged_ratio/1` measures how much of a project rests on judgement.
  """

  alias Factory.Tasks.Criterion

  @levels Criterion.levels()

  @typedoc """
  A criterion evaluation as the verifier produces it, before persisting. `level` is `nil`
  exactly when the verifier did not label it.
  """
  @type evaluation :: %{required(:text) => String.t(), required(:level) => atom() | nil}

  @typedoc "Why the gate does not close."
  @type error :: {:missing_label, [String.t()]} | {:missing_rubric, [String.t()]}

  @doc """
  Closes the verification if and only if every evaluation has a valid level and every
  `:judged` criterion finds a rubric with binary items in `task_text`. Errors name the
  offending criteria by text.

  ## Examples

      iex> Factory.Criteria.ProofLevel.close([%{text: "a", level: :executed}], "")
      {:ok, [%{text: "a", level: :executed}]}

      iex> Factory.Criteria.ProofLevel.close([%{text: "a", level: nil}], "")
      {:error, {:missing_label, ["a"]}}
  """
  @spec close([evaluation()], String.t()) :: {:ok, [evaluation()]} | {:error, error()}
  def close(evaluations, task_text) do
    with :ok <- require_label(evaluations),
         :ok <- require_rubric(evaluations, task_text) do
      {:ok, evaluations}
    end
  end

  defp require_label(evaluations) do
    case unlabelled(evaluations) do
      [] -> :ok
      texts -> {:error, {:missing_label, texts}}
    end
  end

  defp unlabelled(evaluations) do
    evaluations
    |> Enum.reject(&(&1.level in @levels))
    |> Enum.map(& &1.text)
  end

  defp require_rubric(evaluations, task_text) do
    judged = Enum.filter(evaluations, &(&1.level == :judged))

    cond do
      judged == [] -> :ok
      rubric(task_text) != [] -> :ok
      true -> {:error, {:missing_rubric, Enum.map(judged, & &1.text)}}
    end
  end

  @doc """
  The items of the task's `## Rubric` section; empty when the section is missing or has no
  items.

  ## Examples

      iex> Factory.Criteria.ProofLevel.rubric("## Rubric\\n- single item\\n")
      ["- single item"]

      iex> Factory.Criteria.ProofLevel.rubric("no section at all")
      []
  """
  @spec rubric(String.t()) :: [String.t()]
  def rubric(task_text) do
    task_text
    |> to_string()
    |> section("## Rubric")
    |> String.split(~r/\r?\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&Regex.match?(~r/^[-*]\s+\S/, &1))
  end

  # A section runs from its heading to the next `## `, or to the end of the text.
  defp section(text, heading) do
    case String.split(text, heading, parts: 2) do
      [_before, rest] -> rest |> String.split(~r/\n##\s/, parts: 2) |> List.first()
      [_single] -> ""
    end
  end

  @doc """
  The ratio of `:judged` criteria in a list of criteria with `:level`; `0.0` for an empty list.

  ## Examples

      iex> Factory.Criteria.ProofLevel.judged_ratio([])
      0.0

      iex> Factory.Criteria.ProofLevel.judged_ratio([%{level: :judged}, %{level: :executed}])
      0.5
  """
  @spec judged_ratio([%{level: atom()}]) :: float()
  def judged_ratio([]), do: 0.0

  def judged_ratio(criteria) do
    Enum.count(criteria, &(&1.level == :judged)) / length(criteria)
  end
end
