defmodule Factory.Catalog.Selection do
  @moduledoc """
  Decides, in code, WHICH catalog entries go into a dispatch: the agent does not choose, and
  the planner does not either. Two tracks, never more than 2+1:

    * `for_project/2` - up to 2 entries whose label matches the project's stack. Stable per
      project, so the block built from it is cache-friendly.
    * `for_task/3` - at most +1, by a glob rule over the task's areas, from a small table in
      code. No rule matching means `nil`.

  Pure: it only reads `priv/specialists/` through `Factory.Catalog`.

  A retired entry (`retired: yes`) is never selected, on either track. The filter runs BEFORE
  the cut to 2: cutting first would let a retired entry among the first two hide a valid third.
  """

  require Logger

  alias Factory.Catalog

  @project_limit 2

  # Glob -> entry id. The first rule whose glob matches some area wins.
  @area_rules [
    {["**/*.tsx", "**/*.css"], "interface"},
    {["priv/repo/migrations/**", "**/schema*.ex"], "sql-ecto"}
  ]

  @doc """
  Up to 2 ids whose labels intersect `stack`, ordered by id. An empty stack yields `[]`. A stack
  label that matches NO entry logs a warning with that label: it is the queue of what is still
  to be written.
  """
  @spec for_project([String.t()], keyword()) :: [String.t()]
  def for_project(stack, opts \\ [])

  def for_project([], _opts), do: []

  def for_project(stack, opts) do
    entries = Catalog.list(opts)
    Enum.each(stack, &warn_gap(&1, entries))

    entries
    |> Enum.filter(fn entry -> Enum.any?(Catalog.labels(entry), &(&1 in stack)) end)
    |> Enum.reject(&Catalog.retired?/1)
    |> Enum.take(@project_limit)
    |> Enum.map(& &1.id)
  end

  @doc """
  At most +1 id: the first rule of the area table whose glob matches an area, whose id is not
  in `already_used` and whose entry exists and is not retired. `areas` takes `%{path: ...}`
  (what `task.areas` carries) or loose strings.
  """
  @spec for_task([map() | String.t()], [String.t()], keyword()) :: String.t() | nil
  def for_task(areas, already_used, opts \\ []) do
    paths = Enum.map(areas, &path/1)

    Enum.find_value(@area_rules, fn {globs, id} ->
      if id not in already_used and Enum.any?(globs, &any_path_matches?(paths, &1)) and
           active?(id, opts),
         do: id
    end)
  end

  defp active?(id, opts) do
    case Catalog.get(id, opts) do
      nil -> false
      entry -> not Catalog.retired?(entry)
    end
  end

  defp warn_gap(label, entries) do
    unless Enum.any?(entries, &(label in Catalog.labels(&1))) do
      Logger.warning("stack label with no catalog entry: #{inspect(label)}")
    end
  end

  defp path(%{path: path}), do: path
  defp path(path) when is_binary(path), do: path

  defp any_path_matches?(paths, glob) do
    regex = compile(glob)
    Enum.any?(paths, &Regex.match?(regex, &1))
  end

  defp compile(glob) do
    body =
      glob
      |> Regex.escape()
      |> String.replace("\\*\\*", ".*")
      |> String.replace("\\*", "[^/]*")

    Regex.compile!("\\A#{body}\\z")
  end
end
