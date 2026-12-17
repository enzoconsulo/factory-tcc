defmodule Factory.Planner.CriterionFiles do
  @moduledoc """
  The files a criterion RUNS, checked against who creates them (FAB-407.13, R-A9).

  A builder writes only its own `areas` (`Factory.Queue.Exclusion.allow?/2`), so a criterion
  whose command names a project file that does not exist yet can only pass if that file is in
  the `areas` of the criterion's own task or of a task it depends on, directly or through
  others. Otherwise the criterion fails until some LATER task creates the file: the defect of
  plan p4 in the R-M2 measurement, where the criteria of T-003/5/6/7 ran the test files only
  T-008 created (10 refusals, 2 replans).

  A command names a file through its ARGUMENTS (never the program, the first word): a relative
  path with a source, test or data extension, after dropping a runner's location suffix
  (`:12` of `mix test`, `::test_x` of pytest) and a leading `./`. Flags, globs, URLs, package
  specs (`@scope/pkg`), absolute paths and anything climbing out with `..` are left alone, as is
  a dotted module (`http.server`, `tests.test_x`): its "extension" is not one of the list.
  A file under `_management/` is the factory's, not a task's: the factory installs it itself
  (the simulated users' `driver.mjs` is copied AFTER the phase is planned), so it needs no owner.
  """

  alias Factory.Tasks.AreaPath

  @extensions ~w[js mjs cjs jsx ts mts cts tsx vue svelte ex exs erl py rb go rs java kt kts
                 scala sh bash ps1 php cs fs swift dart lua jl c h cc cpp hpp html htm css scss
                 json toml yaml yml xml md txt csv sql ipynb]

  @typedoc "A criterion whose file no task before it creates. `owner` is the task that does, if any."
  @type refusal :: %{task: term(), criterion: String.t(), file: String.t(), owner: term() | nil}

  @doc """
  The criteria of `tasks` (plan maps, string keys, dependencies already complete) that run a
  file missing from the tree at `root` and absent from the `areas` of their task and of every
  task it depends on. `root` `nil` checks nothing.
  """
  @spec unowned([map()], Path.t() | nil) :: [refusal()]
  def unowned(_tasks, nil), do: []

  def unowned(tasks, root) do
    areas = Map.new(tasks, &{&1["id"], List.wrap(&1["areas"])})
    graph = Map.new(tasks, &{&1["id"], List.wrap(&1["dependencies"])})

    for task <- tasks,
        criterion <- List.wrap(task["criteria"]),
        command = command(criterion),
        file <- files(command),
        not File.exists?(Path.join(root, file)),
        owners = [task["id"] | ancestors(graph, task["id"])],
        not Enum.any?(owners, &owns?(areas, &1, file)) do
      %{
        task: task["id"],
        criterion: String.trim(criterion["text"] || ""),
        file: file,
        owner: Enum.find(Map.keys(areas) |> Enum.sort(), &owns?(areas, &1, file))
      }
    end
  end

  @doc """
  The project files `command` names as arguments, as written (normalised only by dropping the
  runner's location suffix and a leading `./`).

  ## Examples

      iex> Factory.Planner.CriterionFiles.files("mix test test/a_test.exs:12 --trace")
      ["test/a_test.exs"]
      iex> Factory.Planner.CriterionFiles.files("python -m http.server")
      []
  """
  @spec files(String.t()) :: [String.t()]
  def files(command) do
    command
    |> String.split()
    |> Enum.drop(1)
    |> Enum.flat_map(&file/1)
    |> Enum.uniq()
  end

  defp file(token) do
    path =
      token
      |> String.replace(~r/::.*\z/, "")
      |> String.replace(~r/(:\d+)+\z/, "")
      |> strip_dot_slash()

    if project_path?(token, path) and extension?(path) and not factory_file?(path),
      do: [path],
      else: []
  end

  defp strip_dot_slash("./" <> rest), do: strip_dot_slash(rest)
  defp strip_dot_slash(".\\" <> rest), do: strip_dot_slash(rest)
  defp strip_dot_slash(path), do: path

  defp project_path?(token, path) do
    path != "" and
      not String.starts_with?(token, ["-", "@", "~", "/", "\\"]) and
      not String.contains?(token, ["://", "=", "*", "?", "[", "{", "$", "..", "%"]) and
      not Regex.match?(~r/\A[A-Za-z]:/, path)
  end

  defp factory_file?(path), do: AreaPath.covers?("_management", path)

  defp extension?(path) do
    case Path.extname(path) do
      "." <> extension -> String.downcase(extension) in @extensions
      _none -> false
    end
  end

  defp owns?(areas, id, file), do: Enum.any?(Map.get(areas, id, []), &AreaPath.covers?(&1, file))

  # Every task `id` reaches through `dependencies`. The graph is acyclic by now, but `seen` keeps
  # the walk finite regardless.
  defp ancestors(graph, id), do: walk(Map.get(graph, id, []), graph, MapSet.new([id])) -- [id]

  defp walk([], _graph, seen), do: MapSet.to_list(seen)

  defp walk([id | rest], graph, seen) do
    if MapSet.member?(seen, id),
      do: walk(rest, graph, seen),
      else: walk(Map.get(graph, id, []) ++ rest, graph, MapSet.put(seen, id))
  end

  defp command(%{"command" => command}) when is_binary(command) do
    if String.trim(command) != "", do: command
  end

  defp command(_criterion), do: nil
end
