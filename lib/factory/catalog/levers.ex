defmodule Factory.Catalog.Levers do
  @moduledoc """
  The three levers that make an agent USE the catalog index instead of ignoring it
  (FAB-707.23). Each one is switchable on its own so the canary can measure them apart:

    * `:l1` - the index as a trigger: one line per entry, "Use when ...", listing only the entries NOT
      injected in this dispatch (`Factory.Dispatch`).
    * `:l2` - one doctrine line telling the role to call `catalog(id)` before touching files
      or tasks that match an index entry (`Factory.Queue.Worker.doctrine_for/3`).
    * `:l3` - a contextual hint appended to a read/write/edit result when the touched path
      matches an entry that was neither injected nor requested, once per entry per dispatch
      (`Factory.Tools.CatalogHint`).

  `opts[:levers]` (a list of those atoms) wins; otherwise `config :factory, :catalog_levers`;
  otherwise none, which is the behaviour before this task.
  """

  @all [:l1, :l2, :l3]

  @doc "The levers on for these `opts`."
  @spec enabled(keyword()) :: [atom()]
  def enabled(opts \\ []) do
    case Keyword.fetch(opts, :levers) do
      {:ok, levers} -> levers
      :error -> Application.get_env(:factory, :catalog_levers, [])
    end
  end

  @doc "Is `lever` on for these `opts`?"
  @spec on?(atom(), keyword()) :: boolean()
  def on?(lever, opts \\ []), do: lever in enabled(opts)

  @doc "Every lever, for the canary arms."
  @spec all() :: [atom()]
  def all, do: @all
end
