defmodule Factory.SimulatedUsers.SsrTest do
  @moduledoc """
  Semantic similarity rating (FAB-705.4, layer b) with a test embedder whose vectors are
  chosen by hand: anchor i is the basis vector e_i. `Factory.Embedder.Fake` hashes without
  meaning, so it cannot test SSR.
  """

  use ExUnit.Case, async: true

  alias Factory.SimulatedUsers.Ssr

  defmodule AnchorEmbedder do
    @moduledoc false
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: 5

    @impl true
    def embed(texts), do: {:ok, Enum.map(texts, &vector/1)}

    defp vector("quero usar hoje"), do: basis(4)
    defp vector("jamais"), do: basis(0)
    defp vector("meio a meio"), do: [0.0, 0.0, 1.0, 0.0, 0.0]

    defp vector(text) do
      case Enum.find_index(Ssr.anchors(), &(&1 == text)) do
        nil -> [1.0, 1.0, 1.0, 1.0, 1.0]
        i -> basis(i)
      end
    end

    defp basis(i), do: for(j <- 0..4, do: if(i == j, do: 1.0, else: 0.0))
  end

  defmodule DownEmbedder do
    @moduledoc false
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: 5

    @impl true
    def embed(_texts), do: {:error, :offline}
  end

  test "five constant anchors written in Portuguese" do
    assert [first, _, _, _, last] = Ssr.anchors()
    assert first =~ "de jeito nenhum"
    assert last =~ "com certeza"
  end

  test "the vector of anchor 5 scores above 4; the vector of anchor 1 below 2" do
    assert {:ok, %{expected: high}} = Ssr.score("quero usar hoje", embedder: AnchorEmbedder)
    assert high > 4
    assert {:ok, %{expected: low}} = Ssr.score("jamais", embedder: AnchorEmbedder)
    assert low < 2
  end

  test "the distribution has 5 values that sum to 1" do
    for text <- ["quero usar hoje", "jamais", "meio a meio", "qualquer coisa"] do
      assert {:ok, %{distribution: dist, expected: expected}} =
               Ssr.score(text, embedder: AnchorEmbedder)

      assert length(dist) == 5
      assert_in_delta Enum.sum(dist), 1.0, 1.0e-9
      assert expected >= 1 and expected <= 5
    end

    assert {:ok, %{expected: middle}} = Ssr.score("meio a meio", embedder: AnchorEmbedder)
    assert_in_delta middle, 3.0, 1.0e-9
  end

  test "score_many/2 scores a batch in order" do
    assert {:ok, [a, b]} = Ssr.score_many(["jamais", "quero usar hoje"], embedder: AnchorEmbedder)
    assert a.expected < b.expected
    assert {:ok, []} = Ssr.score_many([], embedder: DownEmbedder)
  end

  test "an embedder error is {:error, _}" do
    assert {:error, :offline} = Ssr.score("jamais", embedder: DownEmbedder)
    assert {:error, :offline} = Ssr.score_many(["a", "b"], embedder: DownEmbedder)
  end
end
