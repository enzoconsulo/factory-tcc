defmodule Factory.SimulatedUsers.Ssr do
  @moduledoc """
  Semantic similarity rating (FAB-705.4, layer b; Maier et al., arXiv 2510.08338): the
  persona answers the intent question in FREE TEXT, never with a number, and the text
  becomes a distribution over five fixed anchors written in Portuguese, from "would not use
  it at all" (1) to "would use it for sure, today" (5).

  Per text: the cosine similarity with each anchor, minus the smallest, plus `epsilon`,
  normalized to sum 1; `expected` is the mean of 1..5 under that distribution. The anchors
  are embedded once per batch (`score_many/2`), in the same call as the texts.

  The embedder comes by option (`:embedder`, default `Factory.Embedder.configured/0`).
  `Factory.Embedder.Fake` hashes without meaning: it keeps the suite offline, it does NOT
  rate anything.
  """

  @anchors [
    "Não usaria isto de jeito nenhum.",
    "Acho que não usaria isto.",
    "Talvez usasse isto; não tenho certeza.",
    "Acho que usaria isto.",
    "Usaria isto com certeza, hoje mesmo."
  ]

  @epsilon 0.01

  @type score :: %{expected: float(), distribution: [float()]}

  @doc "The five anchors, from 1 (would not use it) to 5 (would use it today)."
  @spec anchors() :: [String.t()]
  def anchors, do: @anchors

  @doc "The score of one text. `opts`: `:embedder`, `:epsilon` (#{@epsilon})."
  @spec score(String.t(), keyword()) :: {:ok, score()} | {:error, term()}
  def score(text, opts \\ []) do
    with {:ok, [score]} <- score_many([text], opts), do: {:ok, score}
  end

  @doc "The scores of `texts`, in order, with ONE embedding call (anchors included)."
  @spec score_many([String.t()], keyword()) :: {:ok, [score()]} | {:error, term()}
  def score_many(texts, opts \\ [])
  def score_many([], _opts), do: {:ok, []}

  def score_many(texts, opts) do
    embedder = Keyword.get_lazy(opts, :embedder, &Factory.Embedder.configured/0)
    epsilon = Keyword.get(opts, :epsilon, @epsilon)
    expected_count = length(@anchors) + length(texts)

    case embedder.embed(@anchors ++ texts) do
      {:ok, vectors} when length(vectors) == expected_count ->
        {anchors, vectors} = Enum.split(vectors, length(@anchors))
        {:ok, Enum.map(vectors, &rate(&1, anchors, epsilon))}

      {:ok, _vectors} ->
        {:error, :embedding_count}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rate(vector, anchors, epsilon) do
    similarities = Enum.map(anchors, &cosine(vector, &1))
    floor = Enum.min(similarities)
    raw = Enum.map(similarities, &(&1 - floor + epsilon))
    total = Enum.sum(raw)

    distribution =
      if total > 0,
        do: Enum.map(raw, &(&1 / total)),
        else: List.duplicate(1 / length(raw), length(raw))

    expected =
      distribution
      |> Enum.with_index(1)
      |> Enum.reduce(0.0, fn {p, i}, acc -> acc + p * i end)

    %{expected: expected, distribution: distribution}
  end

  defp cosine(a, b) do
    norm = :math.sqrt(dot(a, a)) * :math.sqrt(dot(b, b))
    if norm == 0, do: 0.0, else: dot(a, b) / norm
  end

  defp dot(a, b), do: a |> Enum.zip_with(b, &(&1 * &2)) |> Enum.sum()
end
