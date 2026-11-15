defmodule Factory.Management.Json do
  @moduledoc """
  The one encoding of every JSON the factory writes in a project's `_management/`
  (`roadmap.json`, `roadmap-state.json`, `quality-gates.json`).

  `Jason.encode!(pretty: true)` ends without a newline, and a formatter that looks at the whole
  project (Prettier) fails on that file, which no task may touch (FAB-404.9). Readers do not
  change: the extra `"\\n"` is whitespace to any JSON parser.
  """

  @doc """
  The pretty JSON of `term`, ending in a newline.

  ## Examples

      iex> Factory.Management.Json.encode!(%{"a" => 1})
      ~s({\\n  "a": 1\\n}\\n)
  """
  @spec encode!(term()) :: String.t()
  def encode!(term), do: Jason.encode!(term, pretty: true) <> "\n"
end
