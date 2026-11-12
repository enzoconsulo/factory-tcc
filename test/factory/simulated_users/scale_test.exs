defmodule Factory.SimulatedUsers.ScaleTest do
  @moduledoc """
  The short session of the scale layer (FAB-705.4, layer b): one call per funnel stage, one
  open intent question at the end, never a numeric rating asked, at most 10 calls.
  """

  use ExUnit.Case, async: true

  alias Factory.Provider.Fake
  alias Factory.SimulatedUsers.Profile
  alias Factory.SimulatedUsers.Scale

  @rating ~r/\bnota\b|escala de|1\s*(a|-|–)\s*5/i

  defmodule FlatEmbedder do
    @moduledoc false
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: 2

    @impl true
    def embed(texts), do: {:ok, Enum.map(texts, fn _ -> [1.0, 0.5] end)}
  end

  @profile %Profile{
    id: "u07",
    age_band: :"18-29",
    digital_familiarity: :low,
    hurry: :high,
    skepticism: :high,
    accessibility: :keyboard,
    device: :mobile,
    audience: :target
  }

  @variant %{
    id: "a",
    stages: [
      %{stage: "oferta", text: "Agende seu corte em 1 minuto."},
      %{stage: "preço", text: "Plano mensal: R$ 49."},
      %{stage: "cadastro", text: "<form>e-mail, senha</form>"}
    ]
  }

  defp reply(map) do
    Fake.response(
      blocks: [%{type: :text, text: Jason.encode!(map)}],
      input_tokens: 50,
      cache_read_tokens: 0,
      output_tokens: 5
    )
  end

  defp go(reason \\ "parece útil"), do: reply(%{"continue" => true, "reason" => reason})
  defp stop(reason), do: reply(%{"continue" => false, "reason" => reason})
  defp intent, do: reply(%{"answer" => "Não usaria, achei caro."})

  defp run(variant, script) do
    {:ok, needle} = Fake.start(script: script)

    result =
      Scale.run(@profile, variant, model: "haiku-4.5", needle: needle, embedder: FlatEmbedder)

    {result, needle}
  end

  defp texts(needle) do
    for request <- Fake.seen(needle) do
      Enum.map_join(request.prefix, "\n", & &1.text) <>
        Enum.map_join(request.messages, "\n", & &1.content)
    end
  end

  test "abandoning at stage 2 records abandoned_at and the sentence; intent asked once" do
    {result, needle} = run(@variant, [go(), stop("caro demais"), intent()])

    assert {:ok, r} = result

    assert %{
             profile_id: "u07",
             accessibility: :keyboard,
             variant: "a",
             completed?: false,
             abandoned_at: "preço",
             reason: "caro demais"
           } = r

    assert r.intent.text == "Não usaria, achei caro."
    assert_in_delta r.intent.expected, 3.0, 1.0e-9
    assert r.usage == %{input: 150, output: 15}
    assert length(Fake.seen(needle)) == 3
  end

  test "going through every stage completes the funnel" do
    {result, _needle} = run(@variant, [go(), go(), go(), intent()])
    assert {:ok, %{completed?: true, abandoned_at: nil, reason: nil}} = result
  end

  test "an unreadable answer is an abandonment with reason unreadable" do
    garbage = Fake.response(blocks: [%{type: :text, text: "hmm"}])
    {result, _needle} = run(@variant, [go(), garbage, intent()])
    assert {:ok, %{abandoned_at: "preço", reason: "unreadable", completed?: false}} = result
  end

  test "no request asks for a numeric rating" do
    {_result, needle} = run(@variant, [go(), stop("caro demais"), intent()])
    {_result, needle2} = run(@variant, [go(), go(), go(), intent()])

    for text <- texts(needle) ++ texts(needle2) do
      refute text =~ @rating, "a prompt asks for a rating: #{text}"
    end
  end

  test "never more than 10 calls, however long the funnel" do
    long = %{
      id: "b",
      stages: for(i <- 1..15, do: %{stage: "s#{i}", text: "etapa #{i}"})
    }

    {result, needle} = run(long, List.duplicate(go(), 15) ++ [intent()])

    assert length(Fake.seen(needle)) <= 10
    assert {:ok, %{completed?: false, abandoned_at: nil}} = result
  end

  test "a provider error returns the partial result" do
    {result, _needle} = run(@variant, [go(), {:error, :boom}])
    assert {:error, {:provider, :boom}, %{completed?: false}} = result
  end

  test "funnel/2 counts reached and continued per stage" do
    {{:ok, gone}, _needle} = run(@variant, [go(), stop("caro"), intent()])
    {{:ok, done}, _needle} = run(@variant, [go(), go(), go(), intent()])

    assert [%{variant: "a", sessions: 2, completed: 1, stages: stages}] =
             Scale.funnel([@variant], [gone, done])

    assert [
             %{stage: "oferta", reached: 2, continued: 2},
             %{stage: "preço", reached: 2, continued: 1},
             %{stage: "cadastro", reached: 1, continued: 1}
           ] = stages
  end
end
