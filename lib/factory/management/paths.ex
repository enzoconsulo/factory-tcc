defmodule Factory.Management.Paths do
  @moduledoc """
  The names of the files of a project's `_management/` that more than one module reads, in one
  place (FAB-407.16). Each was a loose string in every reader, and three of them asked for
  `MAPA.md` while the generator (`Factory.Index.CodeMap`) writes `MAP.md`: the phase planner, the
  milestone review and the maintenance planner never got the map. Paths are relative to the
  project root, with `/`.
  """

  @doc "The verification battery (`Factory.Management.CiFile`)."
  @spec ci() :: String.t()
  def ci, do: "_management/ci.json"

  @doc "The generated code map (`Factory.Index.CodeMap`)."
  @spec map() :: String.t()
  def map, do: "_management/MAP.md"

  @doc "The hand-written guide (how things are done)."
  @spec guide() :: String.t()
  def guide, do: "_management/GUIDE.md"

  @doc "The decisions already taken."
  @spec decisions() :: String.t()
  def decisions, do: "_management/DECISIONS.md"

  @doc """
  The project's approved visual contract (tokens, typography, radius, spacing, components),
  written by the conception and carried into the screen tasks by `Factory.Dispatch`.
  """
  @spec design() :: String.t()
  def design, do: "_management/DESIGN.md"

  @doc "The table of the product's screens and their sketches (`Factory.Conception.Screens`)."
  @spec screens() :: String.t()
  def screens, do: "_management/SCREENS.md"
end
