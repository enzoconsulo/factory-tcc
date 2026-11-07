defmodule Factory.Tools.CatalogHint do
  @moduledoc """
  Lever L3 (FAB-707.23): the contextual hint. When a read/write/edit tool touches a path that
  matches a catalog entry - by the area-glob table of `Factory.Catalog.Selection` or by the
  project's stack - and the entry was neither injected nor requested in this dispatch, the
  tool result gains ONE line telling the agent to call `catalog(id)` first. At most once per
  entry per dispatch: the hint is recorded in the same in-memory log as the requests
  (`Factory.Tools.CatalogEntry`).

  Wraps a bound tool function, so it works the same in the agent loop and in the CLI's
  `ToolServer` (both call the bound functions). An error result passes through untouched.
  """

  alias Factory.Catalog.Selection
  alias Factory.Tools.CatalogEntry

  @typedoc "`log` from `CatalogEntry.start_log/0`; `injected` ids; `stack` labels."
  @type context :: %{log: pid(), injected: [String.t()], stack: [String.t()], opts: keyword()}

  @doc "Wraps `tool` so a successful result for a matching `\"path\"` argument carries the hint."
  @spec wrap((map(), Path.t() -> term()), context()) :: (map(), Path.t() -> term())
  def wrap(tool, context) do
    fn args, root ->
      case tool.(args, root) do
        {:ok, text} when is_binary(text) ->
          {:ok, text <> hints(path(args), context)}

        other ->
          other
      end
    end
  end

  @doc "The text to append for `path`, `\"\"` when there is nothing new to say."
  @spec hints(term(), context()) :: String.t()
  def hints(path, %{log: log} = context) when is_binary(path) and not is_nil(log) do
    seen = CatalogEntry.requested(log) ++ CatalogEntry.hinted(log) ++ context.injected

    path
    |> Selection.for_path(context.stack, context.opts)
    |> Enum.reject(&(&1 in seen))
    |> Enum.map_join(fn id ->
      CatalogEntry.record_hint(log, id)

      "\n\nCatalog entry `#{id}` applies to this file: call catalog(\"#{id}\") before changing it."
    end)
  end

  def hints(_path, _context), do: ""

  defp path(args) when is_map(args), do: Map.get(args, "path")
  defp path(_args), do: nil
end
