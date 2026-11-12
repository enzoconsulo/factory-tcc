defmodule Factory.Memory.Context do
  @moduledoc """
  Builds the retrieved-context block — the best chunks of the project's history, each citing
  its source — that goes into a dispatch AFTER the cached prefix (`Factory.Prompt.Prefix`).

  The block changes with every task, so it must come after the prefix's last cache breakpoint;
  placing it earlier would invalidate the cache on every dispatch. `append/2` therefore only
  concatenates and never alters the prefix text.

  The block holds at most `max_chunks/0` chunks and `max_bytes/0` bytes. Chunks arrive ranked
  (see `Factory.Memory.Search`), so the cut is always whole chunks from the end of the list; the
  first (most relevant) chunk is always included even if it alone exceeds the byte limit.

  Semantic search is approximate. It does not replace the code map, reading the files a task
  declares, or a database query ("which tasks are blocked" is a WHERE clause).
  """

  require Logger

  alias Factory.Memory.Chunk
  alias Factory.Memory.Search
  alias Factory.Prompt.Prefix

  @max_chunks 8
  @max_bytes 6_000
  @separator "\n\n"

  @typedoc "The finished block, or `nil` when retrieval finds nothing."
  @type t :: String.t() | nil

  @doc "Maximum number of chunks in the block."
  @spec max_chunks() :: pos_integer()
  def max_chunks, do: @max_chunks

  @doc "Byte limit of the block (the first chunk is always included)."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Searches the best chunks for `term` in `project_id` and builds the block, or returns `nil`
  when nothing is found.

  `opts[:searcher]` overrides the retrieval function (default `Factory.Memory.Search.search/2`),
  so the block can be tested without the database.

  Memory only ADDS to the prefix: if the searcher returns `{:error, reason}` (embedder or
  database down), a warning is logged and `nil` is returned, so the dispatch goes ahead without
  the block. A searcher may return a bare list or `{:ok, list}`.
  """
  @spec build(pos_integer(), String.t(), keyword()) :: t()
  def build(project_id, term, opts \\ []) do
    searcher = Keyword.get(opts, :searcher, &Search.search/2)

    case searcher.(project_id, term) do
      {:error, reason} ->
        Logger.warning(
          "Factory.Memory.Context: memory search failed (#{inspect(reason)}), " <>
            "dispatching without a context block"
        )

        nil

      {:ok, chunks} ->
        format(chunks)

      chunks when is_list(chunks) ->
        format(chunks)
    end
  end

  @doc """
  The block of a task, built ONCE per task and attempt: the builder, the verifier and the
  reviewer of one cycle (and a rebuilt message in a worktree) ask for the same `term`, and each
  repeat would embed it and query the database again. The entry is replaced when the attempt or
  the term changes, and dropped by `forget/1` when the task completes (its notes are new history).
  """
  @spec memoized(pos_integer(), term(), String.t(), (-> t())) :: t()
  def memoized(task_id, stamp, term, fun) do
    key = memo_key(task_id)

    case :persistent_term.get(key, nil) do
      {^stamp, ^term, block} ->
        block

      _ ->
        block = fun.()
        :persistent_term.put(key, {stamp, term, block})
        block
    end
  end

  @doc "Drops the memoized block of `task_id`."
  @spec forget(pos_integer()) :: :ok
  def forget(task_id) do
    _ = :persistent_term.erase(memo_key(task_id))
    :ok
  end

  @doc false
  def memo_key(task_id), do: {__MODULE__, :block, task_id}

  @doc """
  Formats already retrieved chunks into the block, within #{@max_chunks} chunks and
  #{@max_bytes} bytes. An empty list returns `nil`.
  """
  @spec format([Chunk.t()]) :: t()
  def format([]), do: nil

  def format(chunks) do
    chunks
    |> Enum.take(@max_chunks)
    |> Enum.map(&chunk_to_text/1)
    |> limit_bytes()
    |> Enum.join(@separator)
  end

  @doc """
  Appends the context block AFTER the built prefix (`Factory.Prompt.Prefix.build/2`). The
  prefix bytes come out unchanged, which is what keeps the cache valid. Only the prefix `text`
  is read, so any map carrying it is accepted (the verifier gate passes a bare `%{text: ...}`).
  """
  @spec append(Prefix.t() | %{required(:text) => String.t(), optional(atom()) => term()}, t()) ::
          String.t()
  def append(%{text: prefix_text}, nil), do: prefix_text

  def append(%{text: prefix_text}, block) when is_binary(block) do
    prefix_text <> @separator <> block
  end

  defp chunk_to_text(%Chunk{source: source, body: body}) do
    "### #{source}\n#{body}"
  end

  defp limit_bytes([first | rest]) do
    {selected, _bytes} =
      Enum.reduce_while(rest, {[first], byte_size(first)}, fn text, {acc, bytes} ->
        new_total = bytes + byte_size(@separator) + byte_size(text)

        if new_total > @max_bytes do
          {:halt, {acc, bytes}}
        else
          {:cont, {[text | acc], new_total}}
        end
      end)

    Enum.reverse(selected)
  end
end
