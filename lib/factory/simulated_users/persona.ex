defmodule Factory.SimulatedUsers.Persona do
  @moduledoc """
  A persona of the simulated users (FAB-705.4, layer a): ONE provider call writes the
  narrative and the restricted role (what the persona CANNOT do) over a profile sampled in
  code (`Factory.SimulatedUsers.Profile`). The model never invents the person: the prompt
  says the attributes are given and cannot change.

  The call has no tools (`tools: [], max_turns: 1`) and the read-only `"reviewer"` role.
  """

  alias Factory.JsonAnswer
  alias Factory.Provider
  alias Factory.Provider.Block
  alias Factory.Provider.Request
  alias Factory.SimulatedUsers.Profile

  @type usage :: %{input: non_neg_integer(), output: non_neg_integer()}

  @type t :: %__MODULE__{
          profile: Profile.t(),
          narrative: String.t(),
          cannot: [String.t()],
          usage: usage()
        }

  defstruct [:profile, :narrative, cannot: [], usage: %{input: 0, output: 0}]

  @role "reviewer"

  @writer """
  Você escreve personas para testes de usabilidade de produtos digitais. Os atributos do \
  perfil são DADOS: não os mude, não acrescente outros e não invente uma pessoa diferente \
  deles. Escreva só a narrativa (quem é, o contexto, como lida com tecnologia) e a lista do \
  que essa pessoa NÃO sabe fazer num site ou aplicativo.\
  """

  @doc """
  Writes the persona of `profile` for `product` (a description in prose). `opts`: `:model`
  (required, there is no default here) and `:needle` (the fake provider).
  """
  @spec build(Profile.t(), String.t(), keyword()) ::
          {:ok, t()}
          | {:error, {:unreadable, :persona, String.t()}}
          | {:error, {:provider, term()}}
  def build(%Profile{} = profile, product, opts) do
    message = """
    Perfil (dado, não muda): #{Profile.describe(profile)}

    Produto: #{product}

    Responda com UM objeto JSON:
    {"narrative": "<quem é esta pessoa, em 3 a 5 frases>", "cannot": ["<o que ela não sabe fazer>"]}
    """

    request = request(Keyword.fetch!(opts, :model), [block(@writer)], message)

    case ask(request, opts) do
      {:ok, text, usage} -> read(profile, text, usage)
      {:error, reason, _usage} -> {:error, {:provider, reason}}
    end
  end

  defp read(profile, text, usage) do
    case JsonAnswer.decode(text, "narrative") do
      {:ok, %{"narrative" => narrative, "cannot" => cannot}}
      when is_binary(narrative) and narrative != "" and is_list(cannot) ->
        if Enum.all?(cannot, &is_binary/1),
          do:
            {:ok,
             %__MODULE__{profile: profile, narrative: narrative, cannot: cannot, usage: usage}},
          else: {:error, {:unreadable, :persona, text}}

      _other ->
        {:error, {:unreadable, :persona, text}}
    end
  end

  @doc "A tool-less, one-turn request in the read-only role."
  @spec request(String.t(), [Block.t()], String.t()) :: Request.t()
  def request(model, prefix, message) do
    %Request{
      model: model,
      role: @role,
      prefix: prefix,
      messages: [%{role: :user, content: message}],
      tools: [],
      max_turns: 1
    }
  end

  @doc "A prefix block that closes a stable segment (cached across the persona's calls)."
  @spec block(String.t()) :: Block.t()
  def block(text), do: %Block{text: text, cache_breakpoint: true}

  @doc """
  ONE paid turn: the answer text and the turn's usage (`input` counts fresh, cache-read and
  cache-write tokens), or the provider's reason with whatever usage the failed session paid.
  """
  @spec ask(Request.t(), keyword()) ::
          {:ok, String.t(), usage()} | {:error, term(), usage()}
  def ask(%Request{} = request, opts) do
    case Provider.chat_paid(request, Keyword.take(opts, [:needle])) do
      {:ok, response} -> {:ok, text(response), usage(response.usage)}
      {:error, {:with_usage, reason, usage}} -> {:error, reason, usage(usage)}
      {:error, reason} -> {:error, reason, %{input: 0, output: 0}}
    end
  end

  defp text(%{final_text: final}) when is_binary(final), do: final

  defp text(response) do
    response.blocks
    |> Enum.filter(&(&1[:type] == :text))
    |> Enum.map_join("\n", &(&1[:text] || ""))
  end

  defp usage(usage) do
    %{
      input: usage.input_tokens + usage.cache_read_tokens + usage.cache_write_tokens,
      output: usage.output_tokens
    }
  end
end
