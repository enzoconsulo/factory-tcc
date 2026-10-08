defmodule Factory.Dispatch do
  @moduledoc """
  Builds an agent's initial message: the four bands of `Factory.Prompt.Prefix`, in the order it
  requires, from a real task and a role. It ties together `Factory.Tools.Catalog` (the role's
  tools), `Factory.Team.Resolution` (the doctrine band), `Factory.Index.CodeMap` (the dense
  index) and the task itself.

  It makes no model request and no network I/O; it only reads the project from disk to build
  the index band, which is local, deterministic and free.

  The caller must preload the task's `:project`, `:specialist`, `:areas` and `:criteria`;
  otherwise assembly raises, on purpose — a partially built prefix is worse than an error.

  The specialist is NOT resolved against the database here: only the preloaded
  `task.specialist` is used. Moving to the latest ACTIVE version (`Factory.Team.resolve/2`) is
  the job of whoever prepares the task for dispatch; an inactive preloaded specialist falls
  back to the generic role and records the defect.

  Retrieved project memory (`Factory.Memory.Context`) is appended AFTER the prefix, never
  inside the cached bands. Without retrieved chunks the text is byte-for-byte the prefix;
  `memory: false` disables retrieval entirely.
  """

  alias Factory.Index.CodeMap
  alias Factory.Memory.Context
  alias Factory.Prompt.Prefix
  alias Factory.Tasks.Task
  alias Factory.Team.Resolution
  alias Factory.Tools.Catalog

  @default_model "sonnet-5"

  @doc """
  Builds the prefix ready for `Factory.Agents.State.new/1`.

  `role` is a `Factory.Tools.Catalog` role (`:builder`, `:verifier`, `:reviewer`, `:planner`,
  ...). `role_text` is the role's fixed doctrine, passed in so this stays testable.

  Options: `:model` (default `"#{@default_model}"`, only relevant to the prefix's minimum
  cacheable warning) and `:memory` (default `true`). An unknown role returns
  `{:error, :unknown_role}`, never silently empty tools.
  """
  @spec build(Task.t(), atom(), String.t(), keyword()) ::
          {:ok, Prefix.t()} | {:error, :unknown_role}
  def build(%Task{} = task, role, role_text, opts \\ []) when is_atom(role) do
    case Catalog.for_role(Atom.to_string(role)) do
      {:error, reason} ->
        {:error, reason}

      {:ok, tools} ->
        model = Keyword.get(opts, :model, @default_model)

        prefix =
          Prefix.build(model,
            tools: tools,
            doctrine: doctrine(task, role, role_text),
            index: index(task),
            task: task_band(task)
          )

        {:ok, with_memory(prefix, task, opts)}
    end
  end

  defp doctrine(task, role, role_text) do
    reference = task.specialist && task.specialist.identifier
    active = List.wrap(task.specialist)

    role
    |> Resolution.resolve(reference, active)
    |> Resolution.doctrine(role_text)
  end

  defp index(task) do
    [root: task.project.path]
    |> CodeMap.extract()
    |> CodeMap.render()
  end

  defp with_memory(prefix, task, opts) do
    if Keyword.get(opts, :memory, true) do
      block = Context.build(task.project_id, search_term(task))
      %{prefix | text: Context.append(prefix, block)}
    else
      prefix
    end
  end

  defp search_term(task) do
    [task.title, task.goal]
    |> Enum.map(&text/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
  end

  defp task_band(task) do
    [
      "#{task.code}: #{task.title}",
      "",
      "## Goal",
      text(task.goal),
      "",
      "## Context",
      text(task.context),
      "",
      "## Areas",
      areas(task.areas),
      "",
      "## Acceptance criteria",
      criteria(task.criteria)
    ]
    |> Enum.join("\n")
  end

  defp areas([]), do: "_none declared._"

  defp areas(areas) do
    areas
    |> Enum.map(& &1.path)
    |> Enum.sort()
    |> Enum.map_join("\n", &"- #{&1}")
  end

  defp criteria([]), do: "_none declared._"

  defp criteria(criteria) do
    criteria
    |> Enum.sort_by(& &1.id)
    |> Enum.map_join("\n", &criterion/1)
  end

  defp criterion(%{command: nil} = criterion), do: "- [ ] #{criterion.text}"

  defp criterion(criterion) do
    "- [ ] #{criterion.text}\n      `verify: #{criterion.command}`"
  end

  defp text(nil), do: ""
  defp text(value), do: String.trim(value)
end
