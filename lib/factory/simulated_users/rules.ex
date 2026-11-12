defmodule Factory.SimulatedUsers.Rules do
  @moduledoc """
  The corrective rule of the simulated users (FAB-705.4), decided in code, without an
  orchestrator model, over a `Factory.SimulatedUsers.Report.summarize/1` summary:

    * (a) a task failed by **2 or more different personas** → one corrective per distinct
      stuck point `{task_id, element}`, `reason: :several_personas`;
    * (b) steps ÷ ideal **> 2 in at least half** of the personas that ran the task → one
      corrective of the whole task, `element: nil`, `reason: :slow`;
    * (c) **any** failure of a persona with `accessibility != :none` → a corrective,
      `reason: :accessibility`;
    * (d) the failure of a single persona, without accessibility → a note
      (`reason: :single_persona`), never a corrective: one persona is not a pattern, and a
      `Factory.Team.Lesson` needs a task this failure does not have.

  No duplicate per `{task_id, element}`: the personas are merged and the stronger reason
  stays (`:accessibility` over `:several_personas` over `:slow`). Every item carries
  `task_id`, `element`, `screen`, `personas` and `reason`. This module only DECIDES; creating
  the tasks is the caller's.
  """

  alias Factory.SimulatedUsers.Report

  @type point :: %{
          task_id: term(),
          element: String.t() | nil,
          screen: String.t() | nil,
          personas: [String.t()],
          reason: :several_personas | :slow | :accessibility | :single_persona
        }

  @priority %{slow: 1, several_personas: 2, accessibility: 3}

  @doc "The correctives and the notes of `summary`, in task order."
  @spec decide(Report.t()) :: %{correctives: [point()], notes: [point()]}
  def decide(%{tasks: tasks}) do
    {correctives, notes} = tasks |> Enum.map(&task/1) |> Enum.unzip()
    %{correctives: Enum.concat(correctives), notes: Enum.concat(notes)}
  end

  defp task(t) do
    failed = Enum.reject(t.personas, & &1.success?)
    several? = failed |> Enum.map(& &1.persona_id) |> Enum.uniq() |> length() >= 2
    {accessible, ordinary} = Enum.split_with(failed, &(&1.accessibility != :none))

    correctives =
      if(several?, do: by_element(t.id, failed, :several_personas), else: []) ++
        slow(t) ++ by_element(t.id, accessible, :accessibility)

    notes = if several?, do: [], else: by_element(t.id, ordinary, :single_persona)

    {merge(correctives), notes}
  end

  defp slow(t) do
    slow = Enum.filter(t.personas, &(&1.ratio != nil and &1.ratio > 2))

    if slow != [] and 2 * length(slow) >= t.ran do
      [%{task_id: t.id, element: nil, screen: nil, personas: ids(slow), reason: :slow}]
    else
      []
    end
  end

  # One point per distinct stuck element, in the order they first appear.
  defp by_element(task_id, rows, reason) do
    rows
    |> Enum.map(&element/1)
    |> Enum.uniq()
    |> Enum.map(fn element ->
      mine = Enum.filter(rows, &(element(&1) == element))

      %{
        task_id: task_id,
        element: element,
        screen: Enum.find_value(mine, &(&1.stuck || %{})[:screen]),
        personas: ids(mine),
        reason: reason
      }
    end)
  end

  defp element(row), do: (row.stuck || %{})[:element]

  defp ids(rows), do: rows |> Enum.map(& &1.persona_id) |> Enum.uniq()

  defp merge(points) do
    points
    |> Enum.reduce({[], %{}}, fn p, {order, by_key} ->
      key = {p.task_id, p.element}

      case by_key do
        %{^key => old} -> {order, Map.put(by_key, key, combine(old, p))}
        _new -> {[key | order], Map.put(by_key, key, p)}
      end
    end)
    |> then(fn {order, by_key} ->
      order |> Enum.reverse() |> Enum.map(&Map.fetch!(by_key, &1))
    end)
  end

  defp combine(old, new) do
    reason =
      if @priority[new.reason] > @priority[old.reason], do: new.reason, else: old.reason

    %{
      old
      | personas: Enum.uniq(old.personas ++ new.personas),
        screen: old.screen || new.screen,
        reason: reason
    }
  end
end
