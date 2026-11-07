defmodule Factory.Tools.CatalogEntry do
  @moduledoc """
  The `catalog(id)` tool: returns the body of ONE catalog entry the dispatch index announced.

  Read-only by construction: it only calls `Factory.Catalog.get/2`, so it is safe for every
  role, the gates included (reading is not writing). A retired entry or an id the catalog does
  not have is refused with the list of valid ids, so the agent can correct itself in one call.

  Every successful request is recorded in an in-memory log (`start_log/0`) so the queue can
  persist, in `dispatches.requested_entries`, which entries the AGENT asked for, apart from the
  ones the code injected.
  """

  alias Factory.Catalog

  @doc "Starts the in-memory log of requested ids. Does not touch the database."
  @spec start_log() :: {:ok, pid()}
  def start_log, do: Agent.start_link(fn -> [] end)

  @doc "The ids served so far, in request order, without repetition."
  @spec requested(pid()) :: [String.t()]
  def requested(log),
    do: log |> Agent.get(& &1) |> Enum.reverse() |> Enum.filter(&is_binary/1) |> Enum.uniq()

  @doc "The ids a contextual hint already named (`Factory.Tools.CatalogHint`), without repetition."
  @spec hinted(pid()) :: [String.t()]
  def hinted(log),
    do:
      log
      |> Agent.get(& &1)
      |> Enum.flat_map(fn
        {:hinted, id} -> [id]
        _ -> []
      end)
      |> Enum.uniq()

  @doc "Records that a hint named `id`, so it is not repeated in this dispatch."
  @spec record_hint(pid(), String.t()) :: :ok
  def record_hint(log, id), do: Agent.update(log, &[{:hinted, id} | &1])

  @doc "Stops the log. Call it after reading `requested/1`."
  @spec stop_log(pid()) :: :ok
  def stop_log(log), do: Agent.stop(log)

  @doc """
  The body of the entry `id`, or `{:error, reason}`. `log` is the pid from `start_log/0` (or
  `nil` to record nothing); `opts[:directory]` points at another catalog directory.
  """
  @spec fetch(term(), pid() | nil, keyword()) :: {:ok, String.t()} | {:error, String.t()}
  def fetch(id, log, opts \\ []) do
    entry = if is_binary(id), do: Catalog.get(id, opts)

    if entry != nil and not Catalog.retired?(entry) do
      if log, do: Agent.update(log, &[entry.id | &1])
      {:ok, entry.body}
    else
      valid = opts |> Catalog.summaries() |> Enum.map_join(", ", &elem(&1, 0))
      {:error, "no catalog entry #{inspect(id)}. Valid ids: #{valid}"}
    end
  end
end
