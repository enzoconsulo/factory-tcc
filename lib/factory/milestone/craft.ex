defmodule Factory.Milestone.Craft do
  @moduledoc """
  The judge of finish (FAB-705.16). It does NOT see the `DESIGN.md`, a sketch, a tile or the name
  of the project (the milestone reviewer scored obedience to the contract and gave 4.0 to a screen
  the client found dull): only the screens, one sentence about the product and three references of
  real products (`Factory.Design.References.pick/3`).

  ONE paid call (`Factory.Provider.chat_paid/2`, `config :factory, :craft_judge` `%{model:,
  enabled:}`), role `"reviewer"`, doctrine `priv/doctrine/craft-judge.md`, no factory tools (the CLI
  keeps its native `Read`, which opens a PNG). The answer is `{"score": 1..5, "better_in_references":
  [...], "strengths": [...], "confidence": ...}`; the score is the WEAKEST screen's.

  The images are COPIED to a folder of the call, where the CLI starts: the references live outside
  the project, and a read outside the root is refused (`:outside_confinement`). It also keeps the
  name of the project out of the paths.

  `judge/2` records nothing: it returns the usage, and the caller charges it where its spend lives.
  """

  alias Factory.Design.References
  alias Factory.JsonAnswer
  alias Factory.Provider
  alias Factory.Provider.Block
  alias Factory.Provider.Request

  @defaults %{model: "opus-5", enabled: true}
  @max_turns 25

  @type result :: %{
          score: 1..5,
          better: [String.t()],
          strengths: [String.t()],
          confidence: String.t() | nil
        }

  @doc "The judge's config: `config :factory, :craft_judge` over the defaults."
  @spec config() :: %{model: String.t(), enabled: boolean()}
  def config, do: Map.merge(@defaults, Application.get_env(:factory, :craft_judge, %{}))

  @doc "Whether the judge runs at all (`enabled`)."
  @spec enabled?() :: boolean()
  def enabled?, do: config().enabled != false

  @doc """
  Judges `screens` (a list of PNG paths). Options: `:surface` (`:web` by default), `:product` (one
  sentence), `:needle` (tests). Returns
  `{:ok, result, usage}`, or `{:error, reason, usage_or_nil}`; with the judge off,
  `{:error, :disabled, nil}`.
  """
  @spec judge([Path.t()], keyword()) ::
          {:ok, result(), map()} | {:error, term(), map() | nil}
  def judge(screens, opts \\ []) do
    cond do
      not enabled?() or screens == [] -> {:error, :disabled, nil}
      not Enum.all?(screens, &File.regular?/1) -> {:error, :missing_screen, nil}
      true -> ask(screens, opts)
    end
  end

  defp ask(screens, opts) do
    folder = Path.join(System.tmp_dir!(), "craft-#{System.unique_integer([:positive])}")
    File.mkdir_p!(folder)

    try do
      ask(screens, opts, folder)
    after
      File.rm_rf(folder)
    end
  end

  defp ask(screens, opts, folder) do
    surface = Keyword.get(opts, :surface, :web)
    product = Keyword.get(opts, :product, "")
    model = config().model

    request = %Request{
      model: model,
      role: "reviewer",
      prefix: [%Block{text: doctrine(), cache_breakpoint: true}],
      messages: [%{role: :user, content: message(screens, surface, product, folder)}],
      tools: [],
      max_turns: @max_turns
    }

    provider_opts = opts |> Keyword.take([:needle]) |> Keyword.put(:root, folder)

    case Provider.chat_paid(request, provider_opts) do
      {:ok, response} -> {:ok, answer(response), response.usage} |> check()
      {:error, {:with_usage, reason, usage}} -> {:error, {:provider, reason}, usage}
      {:error, reason} -> {:error, {:provider, reason}, nil}
    end
  end

  defp check({:ok, {:ok, result}, usage}), do: {:ok, result, usage}
  defp check({:ok, {:error, why}, usage}), do: {:error, why, usage}

  defp answer(response) do
    raw =
      response.blocks
      |> Enum.filter(&(&1[:type] == :text))
      |> Enum.map_join("\n", &(&1[:text] || ""))

    case JsonAnswer.decode(raw, "score") do
      {:ok, %{"score" => score} = answer} when is_integer(score) and score in 1..5 ->
        {:ok,
         %{
           score: score,
           better: strings(answer["better_in_references"], 5),
           strengths: strings(answer["strengths"], 3),
           confidence: if(is_binary(answer["confidence"]), do: answer["confidence"])
         }}

      _unreadable ->
        {:error, :unreadable_answer}
    end
  end

  defp strings(list, max),
    do: list |> List.wrap() |> Enum.filter(&is_binary/1) |> Enum.take(max)

  defp message(screens, surface, product, folder) do
    refs = surface |> References.pick(product) |> Enum.with_index(1)
    screens = for {path, n} <- Enum.with_index(screens, 1), do: copy(path, folder, "screen-#{n}")

    """
    <product>
    Surface: #{surface}. #{String.trim(product)}
    </product>

    <screens>
    #{Enum.map_join(screens, "\n", &"- #{&1}")}
    </screens>

    <references>
    #{Enum.map_join(refs, "\n", &reference_text(&1, folder))}
    </references>

    Open every screen and every reference image with your read tool, then answer with the ONE json block.
    """
  end

  # The name inside the folder: the CLI starts there.
  defp copy(path, folder, name) do
    name = name <> Path.extname(path)
    File.cp!(path, Path.join(folder, name))
    name
  end

  defp reference_text({ref, n}, folder) do
    image =
      if ref.path,
        do: "\n  image: #{copy(ref.path, folder, "reference-#{n}")}",
        else: "\n  (no image: judge by the text)"

    "- #{ref.company}: #{ref.why}#{image}"
  end

  defp doctrine,
    do: File.read!(Application.app_dir(:factory, "priv/doctrine/craft-judge.md"))
end
