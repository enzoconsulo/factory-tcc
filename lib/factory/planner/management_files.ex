defmodule Factory.Planner.ManagementFiles do
  @moduledoc """
  The `_management/` files a criterion needs that nobody will write in time (FAB-407.25, R-Z14).

  `_management/` belongs to the factory, and some of its files the factory writes only AFTER the
  tasks: `_management/conception/quality-gates.json` is written before the milestone. A
  criterion whose text or command cites such a file can never pass while its task is built; the
  R-Z5 measurement's T-011 had one, was refused as an unprovable criterion and replanned into
  three substitutes. It is detectable when the plan is made, without a model.

  A cited path is no finding when it is in the project tree at plan time (`_management/DESIGN.md`,
  `_management/ci.json` of an existing project), when the `areas` of some task cover it or fall
  inside it (the foundation's `_management/ci.json`, the usage task's
  `_management/simulated_users/tasks.json`), or when it is a replay driver the factory
  installs right after the phase is planned (`Factory.SimulatedUsers.replay_command/2`). A bare
  `_management/` (the directory itself) is no path.
  """

  alias Factory.SimulatedUsers
  alias Factory.Tasks.AreaPath

  @typedoc "Criterion number `criterion` (from 1) of task `task` needs `path`."
  @type finding :: %{task: term(), criterion: pos_integer(), path: String.t()}

  @doc """
  The findings of the criteria of `tasks` (plan maps, string keys), with the `areas` of every
  task in `scope` (the plan and, in replanning, the live tasks of the project) counted as
  written. `root` `nil` checks nothing.
  """
  @spec unwritten([map()], [map()], Path.t() | nil) :: [finding()]
  def unwritten(_tasks, _scope, nil), do: []

  def unwritten(tasks, scope, root) do
    areas = Enum.flat_map(scope, &List.wrap(&1["areas"]))
    installed = installed()

    for task <- tasks,
        {criterion, number} <- Enum.with_index(List.wrap(task["criteria"]), 1),
        path <- criterion |> cited() |> Enum.uniq(),
        path not in installed,
        not File.exists?(Path.join(root, path)),
        not Enum.any?(areas, &(is_binary(&1) and AreaPath.overlap?(&1, path))) do
      %{task: task["id"], criterion: number, path: path}
    end
  end

  @doc """
  The `_management/` paths cited in the text or the command of `criterion`, as written, without
  trailing punctuation or slash.

  ## Examples

      iex> Factory.Planner.ManagementFiles.cited(%{"text" => "reads `_management/ci.json`."})
      ["_management/ci.json"]
      iex> Factory.Planner.ManagementFiles.cited(%{"text" => "ignores _management/ entirely"})
      []
  """
  @spec cited(map()) :: [String.t()]
  def cited(criterion) when is_map(criterion) do
    ["text", "command"]
    |> Enum.map(&criterion[&1])
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(&Regex.scan(~r{(?<![\w./-])_management/[\w./-]*[\w-]}, &1))
    |> Enum.map(fn [path] -> path end)
  end

  def cited(_other), do: []

  @typedoc "Task `task` lists an area that covers `path`, a file the factory installs."
  @type owned :: %{task: term(), path: String.t()}

  @doc """
  The installed files (`installed/0`) that the `areas` of `tasks` (plan maps, string keys) cover
  or fall inside, one per task and file (R-U41). The factory writes them again before every
  replay, so what a task writes there is undone at the milestone: no task owns them.
  """
  @spec owned_installed([map()]) :: [owned()]
  def owned_installed(tasks) do
    installed = installed()

    for task <- tasks,
        path <- installed,
        Enum.any?(List.wrap(task["areas"]), &(is_binary(&1) and AreaPath.overlap?(&1, path))) do
      %{task: task["id"], path: path}
    end
  end

  @doc """
  What the factory itself puts in the project after the plan and before the build, and again
  before every replay: the replay driver of a page and of a terminal program (FAB-705.9), and
  the real window's (FAB-705.10).
  """
  @spec installed() :: [String.t()]
  def installed do
    for driver <- [:page, :terminal, :window],
        token <- String.split(SimulatedUsers.replay_command("", driver)),
        String.starts_with?(token, "_management/"),
        do: token
  end
end
