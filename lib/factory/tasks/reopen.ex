defmodule Factory.Tasks.Reopen do
  @moduledoc """
  The human's two doors out of a `blocked` task (FAB-405.5). The state machine does not change:
  `blocked -> cancelled` stays the only exit, and what goes on is always a SUBSTITUTE.

    * `clone/1` ("Reopen", once the human fixed what stopped it: the machine, a file, a key):
      ONE substitute with the same work and a fresh count, in one transaction, without the
      planner. Reopening the same row would not work: kept, `attempts` sends it to the end of
      the ladder at the first dispatch; zeroed, the builder's cycle 1 collides with the old one.
      The clone inherits the original's branch through `Factory.Queue.Inheritance`, like any
      substitute, and, as the second of its lineage, a failure leaves it to the human.
    * `replan/3` ("Replan with a note"): the planner splits it by the same road the machine takes
      (`Factory.Queue.Worker.Settle.replan_now/3`), with the human's note as the reason and
      without the "once per lineage" question (the human is the one asking). The planner runs
      outside the caller's process; a refusal is recorded and the task stays `blocked`.

  Each door records a `human` cycle on the original with the action and the note: the record of
  who decided.
  """

  import Ecto.Query, only: [from: 2]

  alias Ecto.Multi
  alias Factory.Events
  alias Factory.Planner
  alias Factory.Queue.Worker.Settle
  alias Factory.Repo
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task
  alias Factory.Tasks.Transition
  alias Factory.Tools.Output

  @doc """
  Clones a `blocked` task: the substitute keeps the title, goal, context, areas, criteria,
  dependencies, specialist and priority; `replanned_from` is the original, `attempts` is 0 and
  the code is `Factory.Planner.substitute_code(code, 0)`. It is `ready` when every dependency is
  `done`, `backlog` otherwise. Whoever depended on the original now depends on the clone, and
  the original is cancelled, in the same transaction.
  """
  @spec clone(Task.t()) :: {:ok, Task.t()} | {:error, :not_blocked | term()}
  def clone(%Task{id: id}) do
    original = Task |> Repo.get!(id) |> Repo.preload([:areas, :criteria, :dependencies])

    if original.status == :blocked do
      original |> clone_multi() |> Repo.transaction() |> Transition.announce() |> cloned()
    else
      {:error, :not_blocked}
    end
  end

  defp clone_multi(original) do
    depends_on = Enum.map(original.dependencies, & &1.depends_on_id)
    code = Planner.substitute_code(original.code, 0)

    # The transition opens the Multi: the row lock and the `blocked -> cancelled` check come
    # before the writes, all in the same transaction. Starting from `Transition.build/3` (a
    # `Multi.t()`) rather than a bare `Multi.new()` keeps Dialyzer's opacity check quiet.
    original.id
    |> Transition.build(:cancelled)
    |> Multi.insert(:clone, fn _changes ->
      Task.changeset(%Task{}, %{
        project_id: original.project_id,
        code: code,
        title: original.title,
        goal: original.goal,
        context: original.context,
        priority: original.priority,
        specialist_id: original.specialist_id,
        replanned_from_id: original.id,
        status: if(all_done?(depends_on), do: :ready, else: :backlog)
      })
    end)
    |> Multi.run(:copies, fn repo, %{clone: clone} -> copy_work(repo, original, clone) end)
    |> Multi.run(:rewired, fn repo, %{clone: clone} ->
      {count, _} =
        repo.update_all(
          from(d in Dependency, where: d.depends_on_id == ^original.id),
          set: [depends_on_id: clone.id]
        )

      {:ok, count}
    end)
    |> Multi.run(:human, fn repo, %{clone: clone} ->
      human_cycle(
        repo,
        original,
        "reopened",
        "Reopened by a human as #{clone.code}: " <>
          "a clone of the same work, with a fresh count."
      )
    end)
  end

  defp copy_work(repo, original, clone) do
    Enum.each(original.areas, fn area ->
      repo.insert!(Area.changeset(%Area{}, %{task_id: clone.id, path: area.path}))
    end)

    Enum.each(original.criteria, fn criterion ->
      repo.insert!(
        Criterion.changeset(%Criterion{}, %{
          task_id: clone.id,
          text: criterion.text,
          command: criterion.command,
          level: criterion.level,
          needs_app: criterion.needs_app
        })
      )
    end)

    Enum.each(original.dependencies, fn dependency ->
      repo.insert!(
        Dependency.changeset(%Dependency{}, %{
          task_id: clone.id,
          depends_on_id: dependency.depends_on_id
        })
      )
    end)

    {:ok, :copied}
  end

  defp all_done?([]), do: true

  defp all_done?(ids) do
    Repo.aggregate(from(t in Task, where: t.id in ^ids and t.status != :done), :count) == 0
  end

  defp cloned({:ok, %{clone: clone}}), do: {:ok, clone}
  defp cloned({:error, _step, reason, _changes}), do: {:error, reason}

  @doc """
  Asks the planner to split a `blocked` task, with `note` (required) as the reason. The request
  is recorded at once (a `human` cycle, `replan_requested`); the planner runs through
  `opts[:runner]`, a function given the work as a zero-arity function (default: a process under
  `Factory.TaskSupervisor`, so the screen does not wait). A planner that refuses records a
  `replan_refused` cycle with its error, and the task stays `blocked`.

  `opts[:settle]` carries the options of `Settle.replan_now/3` (e.g. `:planner`).
  Returns what the runner returns (default `{:ok, pid}`), `{:error, :empty_note}` or
  `{:error, :not_blocked}`.
  """
  @spec replan(Task.t(), String.t(), keyword()) :: term()
  def replan(%Task{id: id}, note, opts \\ []) when is_binary(note) do
    note = String.trim(note)
    task = Repo.get!(Task, id)

    cond do
      note == "" ->
        {:error, :empty_note}

      task.status != :blocked ->
        {:error, :not_blocked}

      true ->
        {:ok, _cycle} = human_cycle(Repo, task, "replan_requested", note)
        runner = Keyword.get(opts, :runner, &start_outside/1)
        runner.(fn -> run_replan(task, note, Keyword.get(opts, :settle, [])) end)
    end
  end

  defp start_outside(work),
    do: Elixir.Task.Supervisor.start_child(Factory.TaskSupervisor, work)

  defp run_replan(task, note, settle_opts) do
    reason = "a human asked to replan it: " <> note

    case Settle.replan_now(task, reason, settle_opts) do
      {:ok, substitutes} ->
        {:ok, substitutes}

      {:error, error} ->
        {:ok, _cycle} = human_cycle(Repo, task, "replan_refused", inspect(error))

        # Nothing moved, but the board must show the refusal (the same shape `Controls` uses).
        Events.task_transition(%{
          task_id: task.id,
          project_id: task.project_id,
          from: :blocked,
          to: :blocked,
          reason: :replan_refused
        })

        {:error, error}
    end
  end

  # Human cycles are numbered past every earlier one of the task's, so a second action never
  # collides with the first (cycles are unique per task, number and role).
  defp human_cycle(repo, task, outcome, report) do
    last =
      repo.one(
        from(c in Cycle,
          where: c.task_id == ^task.id and c.role == "human",
          select: max(c.number)
        )
      )

    repo.insert(
      Cycle.changeset(%Cycle{}, %{
        task_id: task.id,
        number: max((last || 0) + 1, max(task.attempts, 1)),
        role: "human",
        outcome: outcome,
        report: Output.storable(report)
      })
    )
  end

  @doc """
  What the card of each `blocked` task shows: the motive of its last block (the newest `ladder`
  cycle) and the last human action on it, by task id.
  """
  @spec blocked_details([integer()]) :: %{integer() => %{motive: String.t() | nil, human: map()}}
  def blocked_details([]), do: %{}

  def blocked_details(task_ids) do
    cycles =
      Repo.all(
        from(c in Cycle,
          where: c.task_id in ^task_ids and c.role in ["ladder", "human"],
          order_by: [asc: c.id],
          select: %{task_id: c.task_id, role: c.role, outcome: c.outcome, report: c.report}
        )
      )

    Map.new(task_ids, fn id ->
      own = Enum.filter(cycles, &(&1.task_id == id))

      {id,
       %{
         motive: last_of(own, "ladder", & &1.report),
         human: last_of(own, "human", &Map.take(&1, [:outcome, :report]))
       }}
    end)
  end

  @doc "The last `human` cycle of a task (`%{outcome, report}`), or `nil`."
  @spec last_human_action(integer()) :: %{outcome: String.t(), report: String.t()} | nil
  def last_human_action(task_id), do: blocked_details([task_id])[task_id].human

  defp last_of(cycles, role, pick) do
    case cycles |> Enum.filter(&(&1.role == role)) |> List.last() do
      nil -> nil
      cycle -> pick.(cycle)
    end
  end
end
