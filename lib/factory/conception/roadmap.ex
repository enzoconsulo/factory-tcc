defmodule Factory.Conception.Roadmap do
  @moduledoc """
  The roadmap of a whole project (FAB-407.4, step E), validated by CODE before anything is
  written. A roadmap is a list of phases, each with an objective, deliverables, an EXECUTABLE
  milestone, 8 to 12 planned tasks and the phases it depends on.

  Refused, with the reason, and nothing is written by the caller:

    * text that is not JSON, or has no `phases` list (`:invalid_json`, `:phases_missing`);
    * a phase missing a field, or with a repeated id (`:invalid_phase`, `:duplicate_phase`);
    * a milestone whose command the criteria allowlist refuses (`:milestone_not_executable`) -
      the SAME sensor (`Factory.Criteria.Allowlist`) the verifier uses at verification time;
    * a phase with fewer than 8 or more than 12 planned tasks (`:planned_tasks_out_of_range`);
    * a dependency on an unknown phase, or a cycle between phases (`:unknown_dependency`,
      `:phase_dependency_cycle`), checked by the planner's own graph walk.
  """

  alias Factory.Criteria.Allowlist
  alias Factory.Planner

  @min_tasks 8
  @max_tasks 12

  @doc "Accepted number of planned tasks per phase."
  @spec task_range() :: Range.t()
  def task_range, do: @min_tasks..@max_tasks

  @doc """
  Extracts the LAST JSON object that carries `phases` from an agent's answer: a fenced block
  first, else any balanced object in the text.

  Returns `{:ok, map, prose}` where `prose` is the text without that block, or
  `{:error, :response_without_json}` / `{:error, {:invalid_json, reason}}`.
  """
  @spec extract(String.t()) :: {:ok, map(), String.t()} | {:error, term()}
  def extract(text) when is_binary(text) do
    blocks = Regex.scan(~r/```[a-zA-Z]*[ \t]*\r?\n(.*?)\s*```/s, text)

    with_phases =
      blocks
      |> Enum.reverse()
      |> Enum.find(fn [_, body] -> match?({:ok, %{"phases" => _}}, Jason.decode(body)) end)

    # `JsonAnswer` first: its balanced-brace scan survives a ``` inside a string, which cuts the
    # fence regex short. The fence regex stays as the fallback (and for the invalid-block error).
    chosen = loose(text) || with_phases || List.last(blocks)

    case chosen do
      nil ->
        {:error, :response_without_json}

      {map, source} ->
        prose = text |> String.replace(source, "", global: false) |> drop_empty_fences()
        {:ok, map, String.trim(prose)}

      [whole, body] ->
        case Jason.decode(body) do
          {:ok, map} when is_map(map) ->
            {:ok, map, text |> String.replace(whole, "", global: false) |> String.trim()}

          {:ok, _other} ->
            {:error, {:invalid_json, :not_an_object}}

          {:error, reason} ->
            {:error, {:invalid_json, reason}}
        end
    end
  end

  # Taking the JSON out of its fence leaves the fence behind.
  defp drop_empty_fences(text), do: Regex.replace(~r/```[a-zA-Z]*\s*```/, text, "")

  # No fenced block carries `phases`: the roadmap may be unfenced or buried in prose
  # (`Factory.JsonAnswer`, FAB-407.4).
  defp loose(text) do
    case Factory.JsonAnswer.locate(text, "phases") do
      {:ok, map, source} -> {map, source}
      {:error, :not_json} -> nil
    end
  end

  @doc "Validates a decoded roadmap and returns it normalised (trimmed, with defaults)."
  @spec validate(term()) :: {:ok, map()} | {:error, term()}
  def validate(%{"phases" => [_ | _] = phases}) do
    with {:ok, phases} <- validate_phases(phases),
         :ok <- validate_dependencies(phases) do
      {:ok, %{"phases" => phases}}
    end
  end

  def validate(_other), do: {:error, :phases_missing}

  defp validate_phases(phases) do
    phases
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {phase, index}, {:ok, acc} ->
      case validate_phase(phase, index, acc) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp validate_phase(%{} = phase, index, previous) do
    id = text(phase["id"])

    with :ok <- required(index, id, "id"),
         :ok <- unique(id, previous),
         :ok <- required(id, text(phase["title"]), "title"),
         :ok <- required(id, text(phase["objective"]), "objective"),
         {:ok, deliverables} <- non_empty_list(id, phase["deliverables"], "deliverables"),
         {:ok, milestone} <- validate_milestone(id, phase["milestone"]),
         {:ok, tasks} <- validate_tasks(id, phase["planned_tasks"]),
         {:ok, deps} <- depends_on(id, phase["depends_on"]) do
      {:ok,
       %{
         "id" => id,
         "title" => text(phase["title"]),
         "objective" => text(phase["objective"]),
         "deliverables" => deliverables,
         "milestone" => milestone,
         "planned_tasks" => tasks,
         "depends_on" => deps
       }}
    end
  end

  defp validate_phase(_other, index, _previous), do: {:error, {:invalid_phase, index, "object"}}

  defp required(where, "", field), do: {:error, {:invalid_phase, where, field}}
  defp required(_where, _value, _field), do: :ok

  defp unique(id, previous) do
    if Enum.any?(previous, &(&1["id"] == id)), do: {:error, {:duplicate_phase, id}}, else: :ok
  end

  defp non_empty_list(id, list, field) when is_list(list) do
    items = list |> Enum.map(&text/1) |> Enum.reject(&(&1 == ""))
    if items == [], do: {:error, {:invalid_phase, id, field}}, else: {:ok, items}
  end

  defp non_empty_list(id, _other, field), do: {:error, {:invalid_phase, id, field}}

  defp validate_milestone(id, %{} = milestone) do
    criterion = text(milestone["criterion"])
    command = text(milestone["command"])

    cond do
      criterion == "" ->
        {:error, {:invalid_phase, id, "milestone.criterion"}}

      command == "" ->
        {:error, {:milestone_not_executable, id, :no_command}}

      true ->
        case Allowlist.check(command) do
          {:ok, _argv} -> {:ok, %{"criterion" => criterion, "command" => command}}
          {:refused, reason} -> {:error, {:milestone_not_executable, id, reason}}
        end
    end
  end

  defp validate_milestone(id, _other), do: {:error, {:milestone_not_executable, id, :no_command}}

  defp validate_tasks(id, tasks) when is_list(tasks) do
    items = tasks |> Enum.map(&text/1) |> Enum.reject(&(&1 == ""))

    if length(items) in @min_tasks..@max_tasks do
      {:ok, items}
    else
      {:error, {:planned_tasks_out_of_range, id, length(items)}}
    end
  end

  defp validate_tasks(id, _other), do: {:error, {:planned_tasks_out_of_range, id, 0}}

  defp depends_on(_id, nil), do: {:ok, []}
  defp depends_on(_id, list) when is_list(list), do: {:ok, Enum.map(list, &text/1)}
  defp depends_on(id, _other), do: {:error, {:invalid_phase, id, "depends_on"}}

  defp validate_dependencies(phases) do
    ids = MapSet.new(phases, & &1["id"])
    graph = Map.new(phases, &{&1["id"], &1["depends_on"]})

    cond do
      Enum.any?(graph, fn {_id, deps} -> Enum.any?(deps, &(&1 not in ids)) end) ->
        {:error, :unknown_dependency}

      Planner.cyclic?(graph) ->
        {:error, :phase_dependency_cycle}

      true ->
        :ok
    end
  end

  defp text(value) when is_binary(value), do: String.trim(value)
  defp text(value) when is_integer(value), do: Integer.to_string(value)
  defp text(_other), do: ""
end
