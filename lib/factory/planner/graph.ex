defmodule Factory.Planner.Graph do
  @moduledoc """
  The shape of a plan's dependency graph, read off the task maps of the plan JSON (string keys:
  `"id"`, `"areas"`, `"dependencies"`, optional `"reads"`). Pure.

  The build time of a project is the DEPTH of this graph, not the number of tasks: tasks run at
  the same time when their dependencies are done and their `areas` do not cross. A dependency
  is data flow - B depends on A only if B reads, imports or runs a file A creates - so an edge
  with no such file behind it is a lost turn.

      iex> tasks = [
      ...>   %{"id" => 1, "areas" => ["a"]},
      ...>   %{"id" => 2, "areas" => ["b"], "dependencies" => [1]}
      ...> ]
      iex> Factory.Planner.Graph.shape(tasks)
      %{tasks: 2, width: 1, depth: 2, speedup: 1.0}
      iex> Factory.Planner.Graph.unjustified_edges(tasks)
      [{2, 1}]
  """

  @ci_file Factory.Management.Paths.ci()

  @type task :: map()
  @type id :: term()

  @doc """
  `%{tasks, width, depth, speedup}`: Kahn levels (`depth` levels, `width` the biggest one);
  `speedup = tasks / depth`. Tasks caught in a cycle are not counted in the levels.
  """
  @spec shape([task()]) :: %{
          tasks: non_neg_integer(),
          width: non_neg_integer(),
          depth: non_neg_integer(),
          speedup: float()
        }
  def shape(tasks) do
    sizes = tasks |> levels() |> Enum.map(&length/1)
    depth = length(sizes)

    %{
      tasks: length(tasks),
      width: Enum.max(sizes, fn -> 0 end),
      depth: depth,
      speedup: if(depth == 0, do: 0.0, else: Float.round(length(tasks) / depth, 2))
    }
  end

  defp levels(tasks) do
    deps = Map.new(tasks, &{&1["id"], dependencies(&1)})
    peel(Map.keys(deps), deps, [], [])
  end

  # `done` and `seen` (in `reach/3`) are lists, not MapSets: plans are a few dozen tasks, and a
  # MapSet passed to a private recursive function trips Dialyzer's opacity check.

  defp peel([], _deps, _done, acc), do: Enum.reverse(acc)

  defp peel(pending, deps, done, acc) do
    {ready, rest} =
      Enum.split_with(pending, fn id -> Enum.all?(Map.fetch!(deps, id), &(&1 in done)) end)

    if ready == [],
      do: Enum.reverse(acc),
      else: peel(rest, deps, ready ++ done, [ready | acc])
  end

  @doc """
  The edges `{b, a}` (b depends on a) with no file behind them: `areas(a)` shares nothing with
  `reads(b)` plus `areas(b)`. The edge to the owner of `_management/ci.json` (the foundation)
  is exempt.
  """
  @spec unjustified_edges([task()]) :: [{id(), id()}]
  def unjustified_edges(tasks) do
    by_id = Map.new(tasks, &{&1["id"], &1})

    for b <- tasks,
        a_id <- dependencies(b),
        a = Map.get(by_id, a_id),
        not justified?(a, b) do
      {b["id"], a_id}
    end
  end

  defp justified?(a, b) do
    owned = areas(a)
    @ci_file in owned or not MapSet.disjoint?(owned, MapSet.union(reads(b), areas(b)))
  end

  @doc """
  Paths in the `areas` of 3 or more tasks, in any order (with or without a dependency between
  them): `[{path, [ids]}]`, sorted by path. Such a file is an axis: the tasks that write it can
  only run one after the other.
  """
  @spec hub_files([task()]) :: [{String.t(), [id()]}]
  def hub_files(tasks) do
    tasks
    |> by_path(&areas/1)
    |> Enum.filter(fn {_path, ids} -> length(ids) >= 3 end)
    |> Enum.sort()
  end

  @doc """
  Files in the `reads` of 2 or more tasks that are not in the `areas` of exactly ONE task:
  `[{path, readers, owners}]`, sorted by path, `owners` empty when nobody writes the file. A
  file several tasks read is a contract, and a contract has one writer. That the writer comes
  before the readers is not checked here: a read of another task's area is a dependency
  (`missing_edges/2`). A file under `_management/` with no owner is the factory's own.
  """
  @spec contract_faults([task()]) :: [{String.t(), [id()], [id()]}]
  def contract_faults(tasks) do
    owners = by_path(tasks, &areas/1)

    for {path, readers} <- Enum.sort(by_path(tasks, &reads/1)),
        length(readers) >= 2,
        owned_by = Map.get(owners, path, []),
        length(owned_by) != 1,
        owned_by != [] or not String.starts_with?(path, "_management/") do
      {path, readers, owned_by}
    end
  end

  defp by_path(tasks, paths) do
    tasks
    |> Enum.flat_map(fn task -> Enum.map(paths.(task), &{&1, task["id"]}) end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  @doc """
  Maximal chains of 3 or more tasks in which each link has a single dependent (and the
  dependent a single dependency): what waits for A is only B, so they fit in one sitting.
  """
  @spec chains([task()]) :: [[id()]]
  def chains(tasks) do
    deps = Map.new(tasks, &{&1["id"], dependencies(&1)})

    dependents =
      Enum.reduce(deps, %{}, fn {b, as}, acc ->
        Enum.reduce(as, acc, fn a, acc -> Map.update(acc, a, [b], &[b | &1]) end)
      end)

    next = for {a, [b]} <- dependents, Map.get(deps, b) == [a], into: %{}, do: {a, b}
    linked = Map.values(next)

    tasks
    |> Enum.map(& &1["id"])
    |> Enum.reject(&(&1 in linked))
    |> Enum.map(&follow(&1, next, [&1]))
    |> Enum.filter(&(length(&1) >= 3))
  end

  defp follow(id, next, acc) do
    case Map.fetch(next, id) do
      {:ok, b} -> if b in acc, do: Enum.reverse(acc), else: follow(b, next, [b | acc])
      :error -> Enum.reverse(acc)
    end
  end

  @doc """
  `{b, a}` where b reads a file in the areas of a and has no path (direct or transitive) to a:
  the dependency the plan forgot to declare. Not when b reads BETWEEN two writers (FAB-407.13):
  a already waits for b, and every file b reads of a's areas has a version before a - in the
  areas of a task b depends on or, with `root`, already in the project tree. Then b reads that
  earlier version and the order is right; without one, the edge is kept and closes the cycle.
  """
  @spec missing_edges([task()], Path.t() | nil) :: [{id(), id()}]
  def missing_edges(tasks, root \\ nil) do
    ancestors = ancestors(tasks)
    by_id = Map.new(tasks, &{&1["id"], &1})

    for b <- tasks,
        a <- tasks,
        a["id"] != b["id"],
        shared = MapSet.intersection(reads(b), areas(a)),
        MapSet.size(shared) > 0,
        a["id"] not in Map.fetch!(ancestors, b["id"]),
        not read_between?(b["id"], a["id"], shared, {ancestors, by_id, root}) do
      {b["id"], a["id"]}
    end
  end

  @doc """
  `{b, f}` for every task b with no path (direct or transitive) to the foundation f: in a first
  plan everything waits for the foundation, even a task that only writes a document - the
  formatter, linter and runner it installs check every file after it (FAB-407.13). There is a
  foundation only when `root` has no `_management/ci.json` yet and exactly ONE task owns it with
  no dependency; otherwise `[]`, with no guess.
  """
  @spec foundation_edges([task()], Path.t() | nil) :: [{id(), id()}]
  def foundation_edges(_tasks, nil), do: []

  def foundation_edges(tasks, root) do
    with false <- in_tree?(root, @ci_file),
         [f] <- Enum.filter(tasks, &(@ci_file in areas(&1) and dependencies(&1) == [])) do
      ancestors = ancestors(tasks)

      for b <- tasks,
          b["id"] != f["id"],
          f["id"] not in Map.fetch!(ancestors, b["id"]),
          do: {b["id"], f["id"]}
    else
      _no_foundation -> []
    end
  end

  defp read_between?(b, a, shared, {ancestors, by_id, root}) do
    before = Map.fetch!(ancestors, b)
    earlier = Enum.reduce(before, MapSet.new(), &MapSet.union(areas(Map.get(by_id, &1, %{})), &2))

    b in Map.fetch!(ancestors, a) and
      Enum.all?(shared, &(&1 in earlier or in_tree?(root, &1)))
  end

  defp in_tree?(nil, _path), do: false
  defp in_tree?(root, path), do: File.exists?(Path.join(root, path))

  @doc """
  `{a, b, path}`: two tasks with the same area and no path between them (either way), in the
  order they appear in the plan.
  """
  @spec shared_without_path([task()]) :: [{id(), id(), String.t()}]
  def shared_without_path(tasks) do
    ancestors = ancestors(tasks)

    for {a, index} <- Enum.with_index(tasks),
        b <- Enum.drop(tasks, index + 1),
        shared = a |> areas() |> MapSet.intersection(areas(b)) |> Enum.min(fn -> nil end),
        shared != nil,
        b["id"] not in Map.fetch!(ancestors, a["id"]),
        a["id"] not in Map.fetch!(ancestors, b["id"]) do
      {a["id"], b["id"], shared}
    end
  end

  # id => list of every task it depends on, transitively. A cycle cannot loop it.
  defp ancestors(tasks) do
    deps = Map.new(tasks, &{&1["id"], dependencies(&1)})
    Map.new(Map.keys(deps), &{&1, reach(&1, deps, [])})
  end

  defp reach(id, deps, seen) do
    deps
    |> Map.get(id, [])
    |> Enum.reduce(seen, fn dep, seen ->
      if dep in seen, do: seen, else: reach(dep, deps, [dep | seen])
    end)
  end

  defp dependencies(task), do: task |> Map.get("dependencies") |> List.wrap() |> Enum.uniq()
  defp areas(task), do: task |> Map.get("areas") |> paths()
  defp reads(task), do: task |> Map.get("reads") |> paths()

  defp paths(list) do
    list |> List.wrap() |> Enum.filter(&is_binary/1) |> MapSet.new(&String.trim/1)
  end
end
