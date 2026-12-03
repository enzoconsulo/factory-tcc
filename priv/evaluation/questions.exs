defmodule Factory.Memory.Evaluation do
  @moduledoc """
  Measures retrieval quality (`Factory.Memory.Search`) against an answer key of questions with
  KNOWN answers, and acts on the result: it switches the context block off when retrieval falls
  below the baseline, instead of only reporting a number.

  Each pair in `answer_key/0` is `{question, target_phrase}`, taken from the factory's own
  project history (`_management/tasks/*.md`, `DECISIONS.md`, `GUIDE.md`, `PROGRESS.md`).
  `target_phrase` is a LITERAL excerpt that only appears in the right answer, deliberately worded
  differently from the question — the case where keyword search alone fails and semantic search
  should succeed.

  The baseline (`baseline/2`) is not a frozen number: it is computed on demand as the
  keyword-only recall over the SAME corpus and answer key, i.e. the floor hybrid retrieval must
  at least match. Fusing with a weak vector can push hybrid search below plain keyword ranking.

  The test suite runs offline with `Embedder.Fake` (vectors without semantics), so hybrid
  retrieval usually lands below the keyword baseline there — which is exactly what exercises
  the actuator. Real measurements are run outside `mix test` with the real embedder.

  `build_safe_context/3` is the entry point dispatch code should call instead of
  `Factory.Memory.Context.build/3`. It runs the whole answer key on every call, so callers that
  use it per dispatch should cache the verdict.
  """

  alias Ecto.Adapters.SQL
  alias Factory.Memory.Chunk
  alias Factory.Memory.Context
  alias Factory.Memory.Search
  alias Factory.Repo

  @result_limit 8

  @answer_key [
    {"Why does the vector model that runs inside Elixir not work on this Windows machine?",
     "no precompiled XLA archive available for this target"},
    {"Before Ollama was adopted, which embedding adapter was declared the factory default?",
     "is the default adapter of this factory"},
    {"How many chunks of this factory's history were already indexed when the first measurement ran?",
     "There is no real corpus on this machine yet"},
    {"`mix test` fails with connection refused on the database. What is usually wrong?",
     "the database is not up"},
    {"Why does the style check flag a pending-work marker in a Portuguese sentence with the word \"todo\"?",
     "Found a TODO tag"},
    {"The linter complains about line endings after I edit a file on Windows. What is it about?",
     "File is using windows line endings"},
    {"The script says the database did not start, but the process shows up on its own shortly after. What is happening?",
     "syncing data directory"},
    {"Why did a call to `claude` sit idle for a few seconds doing nothing?",
     "waiting for input that never comes"},
    {"A test that runs the suite from inside the suite itself hangs until when?",
     "until the ExUnit timeout"},
    {"Does it matter whether I write `localhost` instead of the IP address to connect to the database?",
     "the client falls back to IPv4 on its own"},
    {"The build shows a permission-denied warning when trying to create a link. What is it about?",
     "colocated assets"},
    {"Why must the CLI adapter be tested against the real program, and not only with fabricated events?",
     "`--verbose` was missing"},
    {"Why can the cost panel not look only at the last run of a task?",
     "underestimated the whole task fourfold"},
    {"If a human stops an agent manually from the screen, does that count as a task failure?",
     "task failure"},
    {"Why was the opening task of stage E5 stopped before it even started running?",
     "OUTSIDE CONFINEMENT"},
    {"What blocked importing the old tasks, before the criterion was changed?",
     "manual copy by the operator"},
    {"Why did every project `insert` hit a null id in an old cycle of the suite?",
     "the TEST database\nwas stale"},
    {"Was the CRLF line-ending problem in the repository, or did it only show up in a local copy?",
     "The CRLF only existed in the copy of"},
    {"Why did the milestone probe use a one-line prompt instead of several lines?",
     "multi-line broke the `.bat`"},
    {"Could the local model embed a thousand chunks in an acceptable time?",
     "aborted after more than 9 minutes of wall time"},
    {"How many agents fit at the same time on a machine with 8 GB of RAM?",
     "builder: 2, verifier: 1, reviewer: 1"}
  ]

  @typedoc "An answer-key pair: the question and a LITERAL phrase from the right answer."
  @type pair :: {question :: String.t(), target_phrase :: String.t()}

  @typedoc """
  Metrics of one measurement against the answer key:

    * `recall_at_8` — fraction of questions whose right chunk appeared in the top 8;
    * `recall_at_1` — fraction whose right chunk came first;
    * `mrr` — Mean Reciprocal Rank: the mean of `1/position` (0 when not found);
    * `mean_position` — mean position of the right chunk (`nil` when none was found).
  """
  @type metrics :: %{
          questions: pos_integer(),
          recall_at_8: float(),
          recall_at_1: float(),
          mrr: float(),
          mean_position: float() | nil
        }

  @doc "The answer key: #{length(@answer_key)} pairs taken from this factory's real history."
  @spec answer_key() :: [pair()]
  def answer_key, do: @answer_key

  @doc """
  Runs the whole answer key (or `opts[:answer_key]`) against `opts[:searcher]` (default
  `Factory.Memory.Search.search/2`) and returns the metrics.

  `searcher` has the shape `fn project_id, term -> [Chunk.t()] end`. If it returns
  `{:error, reason}` (as `Factory.Memory.Search.search/3` does when the embedder fails), the
  question counts as NOT found instead of crashing the caller.
  """
  @spec measure(pos_integer(), keyword()) :: metrics()
  def measure(project_id, opts \\ []) do
    searcher = Keyword.get(opts, :searcher, &Search.search/2)
    pairs = Keyword.get(opts, :answer_key, @answer_key)

    positions =
      Enum.map(pairs, fn {question, target_phrase} ->
        project_id
        |> searcher.(question)
        |> target_position(target_phrase)
      end)

    found = Enum.reject(positions, &is_nil/1)

    %{
      questions: length(pairs),
      recall_at_8: length(found) / length(pairs),
      recall_at_1: Enum.count(positions, &(&1 == 1)) / length(pairs),
      mrr: mean_reciprocal(positions),
      mean_position: mean(found)
    }
  end

  @doc """
  Runs the answer key in the THREE modes of `Factory.Memory.Search` (`:hybrid`, `:vector`,
  `:text`) and returns the metrics of each, keyed by mode. Used to choose the default mode by
  measurement; it is only meaningful with a real embedder configured. `opts` (e.g.
  `:answer_key`) is passed to `measure/2` for each mode.
  """
  @spec measure_all_modes(pos_integer(), keyword()) ::
          %{(:hybrid | :vector | :text) => metrics()}
  def measure_all_modes(project_id, opts \\ []) do
    Map.new(Search.modes(), fn mode ->
      searcher = fn project_id, term -> Search.search(project_id, term, mode: mode) end
      {mode, measure(project_id, Keyword.put(opts, :searcher, searcher))}
    end)
  end

  @doc """
  The baseline: the same metrics as `measure/2`, using ONLY keyword search (`ts_rank_cd`, no
  vectors) — the floor hybrid retrieval must at least match.
  """
  @spec baseline(pos_integer(), keyword()) :: metrics()
  def baseline(project_id, opts \\ []) do
    measure(project_id, Keyword.put(opts, :searcher, &search_text_only/2))
  end

  @doc "`true` when `current` is BELOW `floor` on recall@8 — the switch-off trigger."
  @spec below_baseline?(metrics(), metrics()) :: boolean()
  def below_baseline?(current, floor), do: current.recall_at_8 < floor.recall_at_8

  @doc """
  The actuator. Measures `opts[:searcher]` (default `Search.search/2`) against the answer key
  and the keyword baseline on the SAME project, then:

    * if retrieval is BELOW the baseline, returns `nil` — the factory runs WITHOUT the context
      block;
    * otherwise builds the block with `Factory.Memory.Context.build/3`, using the same searcher
      that was measured.
  """
  @spec build_safe_context(pos_integer(), String.t(), keyword()) :: Context.t()
  def build_safe_context(project_id, term, opts \\ []) do
    searcher = Keyword.get(opts, :searcher, &Search.search/2)
    current = measure(project_id, Keyword.put(opts, :searcher, searcher))
    floor = baseline(project_id, opts)

    if below_baseline?(current, floor) do
      nil
    else
      Context.build(project_id, term, searcher: shield(searcher))
    end
  end

  # When the baseline is also zero (no indexed corpus), a failing searcher reaches this branch;
  # `Context.format/1` would crash on `{:error, _}`, so it is turned into `[]` (no block).
  defp shield(searcher) do
    fn project_id, term ->
      case searcher.(project_id, term) do
        {:error, _reason} -> []
        chunks -> chunks
      end
    end
  end

  defp target_position({:error, _reason}, _target_phrase), do: nil

  defp target_position(chunks, target_phrase) do
    target = normalize(target_phrase)

    case Enum.find_index(chunks, &String.contains?(normalize(&1.body), target)) do
      nil -> nil
      index -> index + 1
    end
  end

  defp normalize(text) do
    text |> String.downcase() |> String.replace(~r/\s+/, " ") |> String.trim()
  end

  defp mean([]), do: nil
  defp mean(positions), do: Enum.sum(positions) / length(positions)

  # MRR averages over ALL questions; a question whose chunk was not found counts as 0.
  defp mean_reciprocal(positions) do
    sum =
      Enum.reduce(positions, 0.0, fn
        nil, acc -> acc
        position, acc -> acc + 1.0 / position
      end)

    sum / length(positions)
  end

  # Same shape as the text half of `Factory.Memory.Search.search/3`, used as the floor.
  defp search_text_only(project_id, term) do
    sql = """
    SELECT id, project_id, source, body, hash
      FROM chunks
     WHERE project_id = $1 AND search @@ plainto_tsquery('english', $2)
     ORDER BY ts_rank_cd(search, plainto_tsquery('english', $2)) DESC
     LIMIT $3
    """

    %{rows: rows} = SQL.query!(Repo, sql, [project_id, term, @result_limit])

    Enum.map(rows, fn [id, project_id, source, body, hash] ->
      %Chunk{id: id, project_id: project_id, source: source, body: body, hash: hash}
    end)
  end
end
