defmodule Factory.SimulatedUsers.Scale do
  @moduledoc """
  The scale layer of the simulated users (FAB-705.4, layer b), used only to RANK variants:
  a short session per profile and variant, with no browser and no memory across sessions.

  A variant is `%{id, stages: [%{stage, text}]}`, the text (or simplified HTML) of each
  funnel stage. One call per stage: the persona answers `{"continue": bool, "reason":
  "short sentence"}`. On abandoning, or at the end, ONE open intent question ("describe, in
  your own words, whether you would use this and why"), scored by
  `Factory.SimulatedUsers.Ssr`.

  No prompt asks for a numeric rating: the texts are module constants. At most `:max_calls`
  (10) provider calls, the intent question included: a funnel longer than that is cut after
  `max_calls - 1` stages (`reason: "call_cap"`, not an abandonment). An unreadable answer
  counts as abandoning that stage with `reason: "unreadable"`.
  """

  alias Factory.JsonAnswer
  alias Factory.SimulatedUsers.Persona
  alias Factory.SimulatedUsers.Profile
  alias Factory.SimulatedUsers.Ssr

  @max_calls 10

  @intent_question "Descreva, com suas palavras, se você usaria isto e por quê."

  @type intent :: %{
          text: String.t(),
          expected: float() | nil,
          distribution: [float()] | nil,
          error: term()
        }

  @type result :: %{
          profile_id: String.t(),
          accessibility: atom(),
          variant: term(),
          completed?: boolean(),
          abandoned_at: term(),
          reason: String.t() | nil,
          intent: intent() | nil,
          usage: %{input: non_neg_integer(), output: non_neg_integer()},
          seen: non_neg_integer()
        }

  @doc "The fixed intent question."
  @spec intent_question() :: String.t()
  def intent_question, do: @intent_question

  @doc """
  Runs `variant` for `profile`. `opts`: `:model` (required), `:needle` (the fake provider),
  `:embedder` (for `Ssr`), `:max_calls` (#{@max_calls}).

  `seen` counts the stages the persona answered. A provider error ends the session:
  `{:error, {:provider, reason}, partial}`, never an abandonment, so it cannot weigh on an
  A/B comparison by accident.
  """
  @spec run(Profile.t(), map(), keyword()) ::
          {:ok, result()} | {:error, {:provider, term()}, result()}
  def run(%Profile{} = profile, %{id: id, stages: stages}, opts) do
    max_calls = Keyword.get(opts, :max_calls, @max_calls)

    cfg = %{
      model: Keyword.fetch!(opts, :model),
      provider_opts: Keyword.take(opts, [:needle]),
      ssr_opts: Keyword.take(opts, [:embedder]),
      prefix: [Persona.block(system(profile))]
    }

    initial = %{
      profile_id: profile.id,
      accessibility: profile.accessibility,
      variant: id,
      completed?: false,
      abandoned_at: nil,
      reason: nil,
      intent: nil,
      usage: %{input: 0, output: 0},
      seen: 0
    }

    taken = Enum.take(stages, max(max_calls - 1, 0))
    cut? = length(taken) < length(stages)

    case walk(cfg, taken, initial, []) do
      {:ok, st} -> st |> close(cut?) |> ask_intent(cfg)
      {:error, reason, st} -> {:error, {:provider, reason}, st}
    end
  end

  defp walk(_cfg, [], st, _history), do: {:ok, st}

  defp walk(cfg, [stage | rest], st, history) do
    case ask(cfg, stage_message(stage, history), st) do
      {:ok, text, st} ->
        st = %{st | seen: st.seen + 1}

        case read_stage(text) do
          {:continue, reason} ->
            walk(cfg, rest, st, history ++ ["#{stage.stage}: seguiu (#{reason})"])

          {:stop, reason} ->
            {:ok, %{st | abandoned_at: stage.stage, reason: reason}}

          :unreadable ->
            {:ok, %{st | abandoned_at: stage.stage, reason: "unreadable"}}
        end

      {:error, reason, st} ->
        {:error, reason, st}
    end
  end

  defp close(%{abandoned_at: nil} = st, true), do: %{st | reason: "call_cap"}
  defp close(%{abandoned_at: nil} = st, false), do: %{st | completed?: true}
  defp close(st, _cut?), do: st

  defp ask_intent(st, cfg) do
    message = """
    #{@intent_question}
    Responda com UM objeto JSON: {"answer": "<sua resposta, com suas palavras>"}
    """

    case ask(cfg, message, st) do
      {:ok, text, st} -> {:ok, %{st | intent: intent(answer(text), cfg.ssr_opts)}}
      {:error, reason, st} -> {:error, {:provider, reason}, st}
    end
  end

  defp intent(text, ssr_opts) do
    case Ssr.score(text, ssr_opts) do
      {:ok, %{expected: e, distribution: d}} ->
        %{text: text, expected: e, distribution: d, error: nil}

      {:error, reason} ->
        %{text: text, expected: nil, distribution: nil, error: reason}
    end
  end

  # An unreadable intent answer is still free text: the raw answer is scored.
  defp answer(text) do
    case JsonAnswer.decode(text, "answer") do
      {:ok, %{"answer" => answer}} when is_binary(answer) -> answer
      _other -> text
    end
  end

  defp read_stage(text) do
    case JsonAnswer.decode(text, "continue") do
      {:ok, %{"continue" => true} = a} -> {:continue, reason(a)}
      {:ok, %{"continue" => false} = a} -> {:stop, reason(a)}
      _other -> :unreadable
    end
  end

  defp reason(%{"reason" => reason}) when is_binary(reason), do: reason
  defp reason(_answer), do: nil

  defp ask(cfg, message, st) do
    request = Persona.request(cfg.model, cfg.prefix, message)

    case Persona.ask(request, cfg.provider_opts) do
      {:ok, text, usage} -> {:ok, text, spend(st, usage)}
      {:error, reason, usage} -> {:error, reason, spend(st, usage)}
    end
  end

  defp spend(st, %{input: input, output: output}) do
    %{st | usage: %{input: st.usage.input + input, output: st.usage.output + output}}
  end

  defp system(profile) do
    """
    Você é uma pessoa vendo um produto digital pela primeira vez. Os seus atributos são \
    DADOS e não mudam: #{Profile.describe(profile)}.

    Você vai ver as etapas de uma página, uma por vez. Em cada etapa, decida como esta \
    pessoa decidiria na vida real: seguir para a próxima etapa ou parar ali. Não existe \
    resposta certa; se esta pessoa pararia, pare.
    """
  end

  defp stage_message(stage, history) do
    [
      history != [] &&
        Enum.join(["Etapas que você já viu:" | Enum.map(history, &"- #{&1}")], "\n"),
      "Etapa atual:\n#{stage.text}",
      ~s(Você seguiria para a próxima etapa? Responda com UM objeto JSON: ) <>
        ~s({"continue": true ou false, "reason": "<uma frase curta, com suas palavras>"})
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join("\n\n")
  end

  @doc """
  The funnel of `results` per variant, in the order of `variants`: per stage, how many
  sessions reached it and how many continued past it; the completed count and the mean
  intent (SSR `expected`, `nil` when none was scored).
  """
  @spec funnel([map()], [result()]) :: [map()]
  def funnel(variants, results) do
    for %{id: id, stages: stages} <- variants do
      mine = Enum.filter(results, &(&1.variant == id))
      scores = for %{intent: %{expected: e}} <- mine, is_number(e), do: e

      %{
        variant: id,
        sessions: length(mine),
        completed: Enum.count(mine, & &1.completed?),
        intent_mean: if(scores == [], do: nil, else: Enum.sum(scores) / length(scores)),
        stages:
          stages
          |> Enum.with_index()
          |> Enum.map(fn {%{stage: stage}, i} ->
            %{
              stage: stage,
              reached: Enum.count(mine, &(&1.seen > i)),
              continued: Enum.count(mine, &continued?(&1, i))
            }
          end)
      }
    end
  end

  # The last stage answered is the abandoned one, if any.
  defp continued?(r, i), do: i < r.seen - 1 or (i == r.seen - 1 and r.abandoned_at == nil)
end
