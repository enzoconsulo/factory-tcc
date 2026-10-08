# Probe of `Embedder.Ollama` against the real service.
#
#     mix run priv/probes/ollama_real.exs
#
# The unit tests run the whole request body under `Req.Test`, never against Ollama. This
# probe checks the environment (configured embedder, column dimension), embeds through both
# entry points, proves there is real semantics on the other side (cosine similarity) and
# measures throughput.
#
# ZERO COST: Ollama is local (127.0.0.1:11434), no key, no invoice. It cannot be part of the
# suite, which runs without network.

alias Factory.Embedder
alias Factory.Memory.Dimension

check = fn label, condition ->
  IO.puts("  [#{if condition, do: "ok", else: "FAILED"}] #{label}")
  condition
end

stop = fn message ->
  IO.puts("\nPROBE FAILED")
  IO.puts(message)
  System.halt(1)
end

handle_network_error = fn reason ->
  message =
    case reason do
      %{reason: cause} when cause in [:econnrefused, :nxdomain, :timeout, :closed] ->
        "Ollama did not answer (#{inspect(cause)}).\n" <>
          "Start the service with `ollama serve` (or check that it is running) " <>
          "and run the probe again."

      other ->
        "Unexpected error talking to Ollama: #{inspect(other)}"
    end

  stop.(message)
end

# ============================================================================
IO.puts(String.duplicate("=", 78))
IO.puts("SECTION A: the environment is correct before measuring anything")
IO.puts(String.duplicate("=", 78))
# ============================================================================

embedder = Embedder.configured()

unless embedder == Factory.Embedder.Ollama do
  stop.(
    "the configured embedder is #{inspect(embedder)}, expected Factory.Embedder.Ollama.\n" <>
      "Check `config :factory, :embedder` in config/dev.exs, and run with `mix run` " <>
      "(dev environment, not test)."
  )
end

IO.puts("  [ok] configured embedder: #{inspect(embedder)}")

section_a? =
  case Dimension.check() do
    :ok ->
      check.("Dimension.check/0 == :ok (column and embedder match)", true)

    {:error, {:dimension_mismatch, column, embedder_dim}} ->
      stop.(
        "chunks.embedding has #{column} dimensions, the configured embedder has #{embedder_dim}.\n" <>
          "Align with: mix run -e \"Factory.Memory.Dimension.align!()\""
      )
  end

# ============================================================================
IO.puts("\n" <> String.duplicate("=", 78))
IO.puts("SECTION B: embed a small batch through BOTH entry points, and check the dimension")
IO.puts(String.duplicate("=", 78))
# ============================================================================

documents = [
  "The cat slept all day on the living room sofa.",
  "The cheese bread recipe takes sour cassava starch and minas cheese.",
  "Postgres stores the vector in a column of type vector, indexed by HNSW.",
  "Heavy rain flooded the city's main avenue last night.",
  "The factory dispatches one task at a time to the executor agent."
]

queries = [
  "how does the database store the embedding vectors?",
  "what is the main ingredient of cheese bread?"
]

{warmup_time_us, warmup_result} = :timer.tc(fn -> Embedder.embed([hd(documents)]) end)

warmup_vector =
  case warmup_result do
    {:ok, [vector]} -> vector
    {:error, reason} -> handle_network_error.(reason)
  end

section_b1? =
  check.(
    "warm-up vector (embed/1) has #{Embedder.dimensions()} dimensions",
    length(warmup_vector) == Embedder.dimensions()
  )

{documents_time_us, documents_result} = :timer.tc(fn -> Embedder.embed(documents) end)

document_vectors =
  case documents_result do
    {:ok, vectors} -> vectors
    {:error, reason} -> handle_network_error.(reason)
  end

section_b2? =
  check.(
    "the #{length(documents)} documents (embed/1) came with #{Embedder.dimensions()} dimensions",
    Enum.all?(document_vectors, &(length(&1) == Embedder.dimensions()))
  )

{queries_time_us, queries_result} =
  :timer.tc(fn -> Embedder.embed_query(queries) end)

query_vectors =
  case queries_result do
    {:ok, vectors} -> vectors
    {:error, reason} -> handle_network_error.(reason)
  end

section_b3? =
  check.(
    "the #{length(queries)} queries (embed_query/1) came with #{Embedder.dimensions()} dimensions",
    Enum.all?(query_vectors, &(length(&1) == Embedder.dimensions()))
  )

# ============================================================================
IO.puts("\n" <> String.duplicate("=", 78))
IO.puts("SECTION C: there is real semantics on the other side (cosine, not eyeballing)")
IO.puts(String.duplicate("=", 78))
# ============================================================================

cosine = fn a, b ->
  norm = fn v -> :math.sqrt(Enum.reduce(v, 0.0, fn x, acc -> acc + x * x end)) end
  product = Enum.zip_reduce(a, b, 0.0, fn x, y, acc -> acc + x * y end)
  product / (norm.(a) * norm.(b))
end

database_query = Enum.at(query_vectors, 0)
right_doc = Enum.at(document_vectors, 2)
wrong_doc = Enum.at(document_vectors, 3)

right_sim = cosine.(database_query, right_doc)
wrong_sim = cosine.(database_query, wrong_doc)

IO.puts("  query: #{inspect(Enum.at(queries, 0))}")
IO.puts("  cosine(query, document about Postgres/vector) . #{Float.round(right_sim, 4)}")
IO.puts("  cosine(query, document about rain) ........... #{Float.round(wrong_sim, 4)}")

section_c? =
  check.(
    "the document that answers the query is closer to it than the unrelated one",
    right_sim > wrong_sim
  )

# ============================================================================
IO.puts("\n" <> String.duplicate("=", 78))
IO.puts("SECTION D: measurement; reference (embeddinggemma, GPU): 7.2 chunks/s")
IO.puts(String.duplicate("=", 78))
# ============================================================================

warmup_time_s = warmup_time_us / 1_000_000
batch_time_s = (documents_time_us + queries_time_us) / 1_000_000
batch_total = length(documents) + length(queries)
chunks_per_second = batch_total / batch_time_s

IO.puts("  warm-up time (1st text, loads the model) ..... #{Float.round(warmup_time_s, 3)} s")

IO.puts(
  "  batch time (#{batch_total} texts) ........................ #{Float.round(batch_time_s, 3)} s"
)

IO.puts("  chunks/second ................................ #{Float.round(chunks_per_second, 2)}")

IO.puts("  reference (embeddinggemma, GPU) .............. 7.2 chunks/s")

# ============================================================================
IO.puts("\n" <> String.duplicate("=", 78))

if Enum.all?([section_a?, section_b1?, section_b2?, section_b3?, section_c?]) do
  IO.puts("PROBE OK")
else
  IO.puts("PROBE FAILED")
  System.halt(1)
end
