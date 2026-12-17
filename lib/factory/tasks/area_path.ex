defmodule Factory.Tasks.AreaPath do
  @moduledoc """
  The ONE rule for how a task area relates to a path: an area covers itself and everything
  BELOW it (`lib/` covers `lib/a.ex`); an area that names a file is exact, because nothing
  exists below a file. Used by the write tool, the commit and the scheduler, so a directory
  area means the same in all four places (FAB-407.5).

  Comparison uses `Factory.Tools.Confinement.normalize/1` (slashes, trailing `/`, and case on
  Windows); the caller keeps the original strings.
  """

  alias Factory.Tools.Confinement

  @doc """
  Does `area` cover `path`?

  ## Examples

      iex> Factory.Tasks.AreaPath.covers?("lib/", "lib/a.ex")
      true
      iex> Factory.Tasks.AreaPath.covers?("lib/a.ex", "lib/a.ex")
      true
      iex> Factory.Tasks.AreaPath.covers?("lib/a.ex", "lib/a.exs")
      false
      iex> Factory.Tasks.AreaPath.covers?("lib", "library/a.ex")
      false
  """
  @spec covers?(String.t(), String.t()) :: boolean()
  def covers?(area, path) do
    area = Confinement.normalize(area)
    path = Confinement.normalize(path)
    path == area or String.starts_with?(path, area <> "/")
  end

  @doc """
  Do two areas touch the same files? True when either covers the other (`lib/` × `lib/a.ex`).
  """
  @spec overlap?(String.t(), String.t()) :: boolean()
  def overlap?(a, b), do: covers?(a, b) or covers?(b, a)

  @doc "No area of `left` overlaps an area of `right`."
  @spec disjoint?(Enumerable.t(), Enumerable.t()) :: boolean()
  def disjoint?(left, right) do
    right = Enum.to_list(right)
    not Enum.any?(left, fn a -> Enum.any?(right, &overlap?(a, &1)) end)
  end
end
