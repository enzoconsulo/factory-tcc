defmodule Factory.Projects.Clone do
  @moduledoc """
  Clones a project's plan so two arms of an experiment (FAB-707.17) start from the same state.

  `clone_plan/3` copies the repository folder (with `.git`) and, in ONE transaction, the project
  row, its specialists, phases with milestones, and tasks with areas, criteria and dependencies,
  remapping every id. Task `status` and `attempts` are copied as they are. A source project that
  already has cycles is refused: cycles carry the cost and verdicts of a run, and a clone is a
  starting point, not a replay.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Projects.Specialist
  alias Factory.Repo
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task

  @doc """
  Clones `project` as `new_name`, with its folder copied to `new_path`.

  Returns `{:ok, new_project}`, or `{:error, reason}` with `:source_has_cycles`,
  `:path_exists`, `{:copy_failed, reason}` or `{:invalid, changeset}`. On any error nothing is
  left behind (no rows, no folder).
  """
  @spec clone_plan(Project.t(), String.t(), Path.t()) :: {:ok, Project.t()} | {:error, term()}
  def clone_plan(%Project{} = project, new_name, new_path) do
    # The caller's struct may predate fields written later (e.g. the stack the profile records):
    # copy what the database holds now, not what the caller happened to load.
    project = Repo.get!(Project, project.id)

    cond do
      has_cycles?(project) -> {:error, :source_has_cycles}
      File.exists?(new_path) -> {:error, :path_exists}
      true -> do_clone(project, new_name, new_path)
    end
  end

  defp has_cycles?(project) do
    Repo.exists?(
      from c in Cycle,
        join: t in Task,
        on: t.id == c.task_id,
        where: t.project_id == ^project.id and c.role != "plan"
    )
  end

  defp do_clone(project, new_name, new_path) do
    result =
      Repo.transaction(fn ->
        with {:ok, copy} <- insert_project(project, new_name, new_path),
             specialists = clone_specialists(project, copy),
             :ok <- clone_phases(project, copy),
             task_ids = clone_tasks(project, copy, specialists),
             :ok <- clone_children(task_ids),
             :ok <- copy_folder(project.path, new_path) do
          copy
        else
          {:error, reason} -> Repo.rollback(reason)
        end
      end)

    with {:error, _} <- result do
      _removed = File.rm_rf(new_path)
      result
    end
  end

  defp insert_project(project, new_name, new_path) do
    attrs = %{
      name: new_name,
      path: new_path,
      domain: project.domain,
      type: project.type,
      stack: project.stack,
      stack_fixed: project.stack_fixed
    }

    case %Project{} |> Project.changeset(attrs) |> Repo.insert() do
      {:ok, copy} -> {:ok, copy}
      {:error, changeset} -> {:error, {:invalid, changeset}}
    end
  end

  defp copy_folder(from, to) do
    File.mkdir_p!(Path.dirname(to))

    case File.cp_r(from, to) do
      {:ok, _} -> :ok
      {:error, reason, _file} -> {:error, {:copy_failed, reason}}
    end
  end

  # Returns %{old_specialist_id => new_specialist_id}.
  defp clone_specialists(project, copy) do
    specialists =
      Repo.all(from s in Specialist, where: s.project_id == ^project.id, order_by: s.id)

    Map.new(specialists, fn s ->
      new =
        %Specialist{}
        |> Specialist.changeset(%{
          project_id: copy.id,
          identifier: s.identifier,
          name: s.name,
          prompt: s.prompt,
          active: s.active,
          origin: s.origin,
          base: s.base
        })
        |> Repo.insert!()

      {s.id, new.id}
    end)
  end

  defp clone_phases(project, copy) do
    phases = Repo.all(from p in Phase, where: p.project_id == ^project.id, order_by: p.position)

    Enum.each(phases, fn phase ->
      new =
        %Phase{}
        |> Phase.changeset(%{
          project_id: copy.id,
          version: phase.version,
          title: phase.title,
          position: phase.position
        })
        |> Repo.insert!()

      milestones =
        Repo.all(from m in Milestone, where: m.phase_id == ^phase.id, order_by: m.position)

      Enum.each(milestones, fn m ->
        %Milestone{}
        |> Milestone.changeset(%{
          phase_id: new.id,
          title: m.title,
          task_code: m.task_code,
          position: m.position,
          corrective: m.corrective
        })
        |> Repo.insert!()
      end)
    end)

    :ok
  end

  # Returns %{old_task_id => new_task_id}; `replanned_from_id` is remapped in a second pass.
  defp clone_tasks(project, copy, specialists) do
    tasks = Repo.all(from t in Task, where: t.project_id == ^project.id, order_by: t.id)

    pairs =
      for t <- tasks do
        new =
          %Task{}
          |> Task.changeset(%{
            project_id: copy.id,
            code: t.code,
            title: t.title,
            goal: t.goal,
            context: t.context,
            status: t.status,
            priority: t.priority,
            attempts: t.attempts,
            specialist_id: t.specialist_id && Map.get(specialists, t.specialist_id)
          })
          |> Repo.insert!()

        {t, new.id}
      end

    ids = Map.new(pairs, fn {old, new_id} -> {old.id, new_id} end)

    pairs
    |> Enum.filter(fn {old, _new_id} -> old.replanned_from_id end)
    |> Enum.each(fn {old, new_id} ->
      Repo.update_all(from(t in Task, where: t.id == ^new_id),
        set: [replanned_from_id: ids[old.replanned_from_id]]
      )
    end)

    ids
  end

  defp clone_children(ids) do
    old_ids = Map.keys(ids)

    Enum.each(Repo.all(from a in Area, where: a.task_id in ^old_ids), fn a ->
      %Area{} |> Area.changeset(%{task_id: ids[a.task_id], path: a.path}) |> Repo.insert!()
    end)

    criteria = Repo.all(from c in Criterion, where: c.task_id in ^old_ids, order_by: c.id)

    Enum.each(criteria, fn c ->
      %Criterion{}
      |> Criterion.changeset(%{
        task_id: ids[c.task_id],
        text: c.text,
        command: c.command,
        level: c.level,
        needs_app: c.needs_app
      })
      |> Repo.insert!()
    end)

    Enum.each(Repo.all(from d in Dependency, where: d.task_id in ^old_ids), fn d ->
      %Dependency{}
      |> Dependency.changeset(%{task_id: ids[d.task_id], depends_on_id: ids[d.depends_on_id]})
      |> Repo.insert!()
    end)

    :ok
  end
end
