defmodule Factory.Memory.Feed do
  @moduledoc """
  Feeds the project's memory from its own history files: the caller of
  `Factory.Memory.Ingestion.process/3` on the real path.

  The history of a project lives in its `_management/` directory: `tasks/*.md` (finished tasks
  with their notes, verification and review), `DECISIONS.md`, `GUIDE.md` and `PROGRESS.md`.
  `run/2` reads those files from disk and ingests them. Ingestion hashes every chunk, so calling
  `run/2` again with unchanged files embeds nothing and duplicates nothing: it is cheap to call
  at every task completion (`Factory.Queue.Worker`), which is where the queue does call it.

  Memory only ADDS to a dispatch, so `run/2` never raises and never stops the caller: a
  failure (embedder down, dimension mismatch, unreadable file) is logged as a warning and
  returned as `{:error, reason}`.
  """

  require Logger

  alias Factory.Memory.Ingestion

  @files ~w[GUIDE.md DECISIONS.md PROGRESS.md]

  @doc "The management files that make up a project's history, relative to its root."
  @spec sources(Path.t()) :: [Ingestion.source()]
  def sources(root) do
    root = String.replace(root, "\\", "/")

    paths =
      Path.wildcard(Path.join(root, "_management/tasks/*.md")) ++
        Enum.map(@files, &Path.join(root, "_management/#{&1}"))

    for path <- paths, File.regular?(path) do
      %{path: Path.relative_to(path, root), content: File.read!(path)}
    end
  end

  @doc """
  Ingests the history of `project` (a map with `:id` and `:path`). `opts` go to
  `Ingestion.process/3` (e.g. `:embedder`). Returns the ingestion result, or `{:error, reason}`.
  """
  @spec run(%{id: pos_integer(), path: Path.t()}, keyword()) ::
          Ingestion.result() | {:error, term()}
  def run(%{id: id, path: path}, opts \\ []) do
    case sources(path) do
      [] ->
        %{inserted: 0, updated: 0, unchanged: 0, embedder_calls: 0}

      sources ->
        case Ingestion.process(id, sources, opts) do
          {:error, reason} = error ->
            warn(id, reason)
            error

          result ->
            result
        end
    end
  rescue
    error ->
      warn(id, Exception.message(error))
      {:error, error}
  end

  defp warn(id, reason) do
    Logger.warning(
      "Factory.Memory.Feed: ingesting the memory of project #{inspect(id)} failed " <>
        "(#{inspect(reason)}); the dispatch goes ahead with the memory it already has"
    )
  end
end
