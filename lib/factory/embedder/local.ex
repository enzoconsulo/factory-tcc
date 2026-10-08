defmodule Factory.Embedder.Local do
  @moduledoc """
  Local embedding via Bumblebee: no network and no per-call cost, at the price of keeping the
  whole model resident in memory.

  Bumblebee, Nx and EXLA together exceed 1 GB, so `mix.exs` only lists them when
  `FACTORY_EMBEDDER_LOCAL=1` is set at `mix deps.get` time (`optional: true` does not stop the
  app's own `deps.get` from fetching them). Because the packages are usually absent, every call
  into them goes through `apply/3`: a compile-time remote call would emit "module not available"
  warnings and fail `mix compile --warnings-as-errors`.

  The measured model is `sentence-transformers/all-MiniLM-L6-v2` (384 dimensions): about 87 MB
  on disk, about 220 MB resident, 15–30 s to load. On Windows EXLA has no precompiled binary,
  so the interpreted `Nx.Defn.Evaluator` is too slow to be usable; that is why
  `Factory.Embedder.Ollama` is the default and this adapter targets Linux/macOS.

  It is a `GenServer` so the model is loaded once: `handle_continue/2` loads it outside
  `init/1`, and `embed/1` serves each batch against the resident model. It is not part of the
  default supervision tree and not the configured embedder in any environment.
  """

  use GenServer

  @behaviour Factory.Embedder

  @dimensions 384
  @default_model "sentence-transformers/all-MiniLM-L6-v2"

  @doc "The optional dependencies of this adapter."
  @spec dependencies() :: [module()]
  def dependencies, do: [Nx, Bumblebee]

  @doc "Whether the optional dependencies are installed and loadable in this build."
  @spec available?() :: boolean()
  def available?, do: Enum.all?(dependencies(), &Code.ensure_loaded?/1)

  @impl Factory.Embedder
  def dimensions, do: @dimensions

  @impl Factory.Embedder
  def embed(texts) when is_list(texts) do
    if available?() do
      GenServer.call(__MODULE__, {:embed, texts}, :infinity)
    else
      {:error, :bumblebee_unavailable}
    end
  end

  def embed(_other), do: {:error, :expected_list}

  @doc "Starts the process and begins loading the model. Requires the optional dependencies."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl GenServer
  def init(opts) do
    if available?() do
      model = Keyword.get(opts, :model, @default_model)
      {:ok, %{serving: nil}, {:continue, {:load, model}}}
    else
      {:stop, :bumblebee_unavailable}
    end
  end

  @impl GenServer
  def handle_continue({:load, model}, state) do
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    {:ok, model_info} = apply(Bumblebee, :load_model, [{:hf, model}])
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    {:ok, tokenizer} = apply(Bumblebee, :load_tokenizer, [{:hf, model}])

    {:noreply, %{state | serving: load_serving(model_info, tokenizer)}}
  end

  defp load_serving(model_info, tokenizer) do
    opts = [output_attribute: :embedding, embedding_processor: :l2_norm]
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    apply(Bumblebee.Text, :text_embedding, [model_info, tokenizer, opts])
  end

  @impl GenServer
  def handle_call({:embed, texts}, _from, %{serving: serving} = state) do
    # credo:disable-for-next-line Credo.Check.Refactor.Apply
    results = apply(Nx.Serving, :run, [serving, texts])
    vectors = Enum.map(results, &tensor_to_list(&1.embedding))

    {:reply, {:ok, vectors}, state}
  end

  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp tensor_to_list(tensor), do: apply(Nx, :to_flat_list, [tensor])
end
