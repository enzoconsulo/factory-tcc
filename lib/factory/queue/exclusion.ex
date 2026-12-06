defmodule Factory.Queue.Exclusion do
  @moduledoc """
  `areas` as the parallelism mutex, enforced at two independent points.

    1. **`batch/2`** — before dispatching: which tasks may run together right now.
    2. **`allow?/2`** — inside the write tool: does the path the agent is writing belong to
       THIS task's `areas`? This makes the rule a property of the system instead of an
       instruction that a badly written prompt could bypass.

  `batch/2` delegates the scheduling rule ("up to N builders with disjoint areas, the verifier
  only on a quiet project, the reviewer alongside anything") to
  `Factory.Tasks.Scheduler.next_steps/2`, the single source of truth, and then re-checks the
  three guarantees on the result, raising if any is broken. The areas guard checks what the
  batch launches (a `ready` builder overlapping another builder); two already-running tasks
  that overlap are logged, not raised. The verifier-alone guarantee holds
  only in `:shared` isolation; in `:worktree` the verifier goes with the builders (each task has
  its own tree). A future scheduler bug that broke
  the mutex shows up as an immediate crash instead of two builders silently editing the same
  file.
  """

  require Logger

  alias Factory.Publishing.Worktree
  alias Factory.Tasks.Area
  alias Factory.Tasks.AreaPath
  alias Factory.Tasks.Scheduler
  alias Factory.Tasks.Scheduler.Step
  alias Factory.Tasks.Task
  alias Factory.Tools.Confinement

  @typedoc "Why a write was refused. Named so the agent understands and does not retry."
  @type reason :: :outside_areas

  @doc """
  Point 1 — before dispatching. The next steps from `Factory.Tasks.Scheduler.next_steps/2`,
  with the `areas` mutex re-checked.

  Accepts the same options as `Scheduler.next_steps/2` (`:max_builders`, defaulting to
  `Scheduler.default_max_builders/0`; `:isolation`, defaulting to the config).
  """
  @spec batch([Task.t()], keyword()) :: [Step.t()]
  def batch(tasks, opts \\ []) do
    max = Keyword.get(opts, :max_builders, Scheduler.default_max_builders())
    steps = Scheduler.next_steps(tasks, opts)

    :ok = check_disjoint_areas(steps)
    :ok = check_verifier_alone(steps, Keyword.get(opts, :isolation) || Worktree.isolation())
    :ok = check_cap(steps, max)

    steps
  end

  @doc """
  Point 2 — inside the write tool. Does `path` belong to this task's `areas`?

  Returns `{:error, :outside_areas}` when the task declares `areas` and the path is not among
  them. An area covers itself and everything below it
  (`Factory.Tasks.AreaPath`). Paths are compared in normalized form (`Factory.Tools.Confinement.normalize/1`),
  because the Windows file system is case-insensitive and accepts both slashes.

  A task WITHOUT declared `areas` may write anywhere: `next_steps/2` already makes such a task
  run alone, with no builder beside it.
  """
  @spec allow?([Area.t()], Path.t()) :: :ok | {:error, reason()}
  def allow?([], _path), do: :ok

  def allow?(areas, path) do
    if Enum.any?(areas, &AreaPath.covers?(&1.path, path)) do
      :ok
    else
      {:error, :outside_areas}
    end
  end

  # Checks what the batch LAUNCHES: a `ready` builder overlapping any other builder raises. Two
  # `in_progress` tasks that already overlap (operator reopening, orphan of a crash) are running
  # already, so raising would only kill the caller: they are logged, once, and the batch goes out.
  @doc false
  @spec check_disjoint_areas([Step.t()]) :: :ok
  def check_disjoint_areas(steps) do
    builders =
      for %{role: :builder, task: task} <- steps,
          set = MapSet.new(task.areas, &Confinement.normalize(&1.path)),
          MapSet.size(set) > 0,
          do: {task, set}

    overlapping =
      for {{a, sa}, i} <- Enum.with_index(builders),
          {{b, sb}, j} <- Enum.with_index(builders),
          i < j,
          not AreaPath.disjoint?(sa, sb),
          do: {a, b}

    {launched, running} =
      Enum.split_with(overlapping, fn {a, b} -> :ready in [a.status, b.status] end)

    if launched != [] do
      raise "Factory.Queue.Exclusion: Scheduler.next_steps/2 returned builders with " <>
              "overlapping areas — mutex invariant broken"
    end

    if running != [] do
      pairs = Enum.map_join(running, ", ", fn {a, b} -> "#{a.code}/#{b.code}" end)
      Logger.warning("Factory.Queue.Exclusion: running tasks with overlapping areas: #{pairs}")
    end

    :ok
  end

  # Public only so it can be tested directly: a correct scheduler never returns overlapping
  # builders, so the guard is unreachable through `batch/2`. Compares by POSITION (`i < j`),
  # not by value, so two IDENTICAL sets are still caught.
  @doc false
  @spec all_disjoint?([MapSet.t()]) :: boolean()
  def all_disjoint?(sets) do
    indexed = Enum.with_index(sets)

    for({a, i} <- indexed, {b, j} <- indexed, i < j, do: AreaPath.disjoint?(a, b))
    |> Enum.all?()
  end

  defp check_verifier_alone(_steps, :worktree), do: :ok

  defp check_verifier_alone(steps, :shared) do
    verifier? = Enum.any?(steps, &(&1.role == :verifier))
    builder? = Enum.any?(steps, &(&1.role == :builder))

    if verifier? and builder? do
      raise "Factory.Queue.Exclusion: Scheduler.next_steps/2 returned a verifier together " <>
              "with a builder — the verifier requires a quiet project"
    else
      :ok
    end
  end

  defp check_cap(steps, max) do
    count = steps |> Enum.filter(&(&1.role == :builder)) |> length()

    if count <= max do
      :ok
    else
      raise "Factory.Queue.Exclusion: Scheduler.next_steps/2 returned #{count} builders, " <>
              "above the cap of #{max}"
    end
  end
end
