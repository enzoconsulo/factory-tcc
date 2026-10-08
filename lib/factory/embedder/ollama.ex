defmodule Factory.Embedder.Ollama do
  @moduledoc """
  Embedding through a local Ollama server — the default adapter, model `embeddinggemma`.

  Ollama speaks its own protocol, so this is a separate module rather than a reconfigured
  `Embedder.Service`:

      POST http://127.0.0.1:11434/api/embed
      {"model": "embeddinggemma", "input": [text, ...], "truncate": true, "keep_alive": "10m"}
      -> {"embeddings": [[float, ...], ...]}

  `embeddinggemma` was trained with per-type prefixes, and retrieval quality depends on them:

      document: "title: none | text: "
      query:    "task: search result | query: "

  `embed/1,2` apply the document prefix (used by ingestion); `embed_query/1,2` apply the query
  prefix (used by search). Callers never see the prefixes.

  Every returned vector is checked against `dimensions/0`; a mismatch returns
  `{:error, {:invalid_dimension, expected, sizes}}` instead of failing later in the database.
  `receive_timeout` defaults to 5 minutes because ingesting a whole project history can take
  minutes. Ollama is local and needs no credential, so this module reads no environment
  variables.

  Configuration comes from `Application.get_env(:factory, Factory.Embedder.Ollama)`, and the
  same keys (`:url`, `:model`, `:dimensions`, `:keep_alive`, `:document_prefix`,
  `:query_prefix`, `:receive_timeout`, plus `Req.Test`'s `:plug`) can be passed as options,
  which is how tests stub the HTTP call.
  """

  @behaviour Factory.Embedder

  @url "http://127.0.0.1:11434"
  @model "embeddinggemma"
  @dimensions 768
  @keep_alive "10m"
  @document_prefix "title: none | text: "
  @query_prefix "task: search result | query: "
  @receive_timeout 300_000

  @impl Factory.Embedder
  def dimensions, do: Keyword.fetch!(config([]), :dimensions)

  @impl Factory.Embedder
  def embed(texts), do: embed(texts, [])

  @doc """
  Embeds documents, with per-call options overriding the application config (`:url`, `:model`,
  `:dimensions`, `:keep_alive`, `:document_prefix`, `:plug`, `:req`, `:receive_timeout`).
  Applies the DOCUMENT prefix to each text.
  """
  @spec embed([String.t()], keyword()) :: {:ok, [[float()]]} | {:error, term()}
  def embed(texts, opts), do: do_embed(texts, opts, :document_prefix, @document_prefix)

  @doc "Embeds a search query with the configured settings, applying the QUERY prefix."
  @impl Factory.Embedder
  @spec embed_query([String.t()]) :: {:ok, [[float()]]} | {:error, term()}
  def embed_query(texts), do: embed_query(texts, [])

  @doc "Like `embed/2`, but applies the QUERY prefix. Same options, plus `:query_prefix`."
  @spec embed_query([String.t()], keyword()) :: {:ok, [[float()]]} | {:error, term()}
  def embed_query(texts, opts),
    do: do_embed(texts, opts, :query_prefix, @query_prefix)

  defp do_embed([], _opts, _prefix_key, _default_prefix), do: {:ok, []}

  defp do_embed(texts, opts, prefix_key, default_prefix) when is_list(texts) do
    if Enum.all?(texts, &is_binary/1) do
      config = config(opts)
      prefix = Keyword.get(config, prefix_key, default_prefix)
      prefixed = Enum.map(texts, &(prefix <> &1))

      case Keyword.fetch(config, :url) do
        {:ok, url} ->
          url |> request(prefixed, config, opts) |> handle(Keyword.fetch!(config, :dimensions))

        :error ->
          {:error, :url_not_configured}
      end
    else
      {:error, :text_not_a_string}
    end
  end

  defp do_embed(_other, _opts, _prefix_key, _default_prefix), do: {:error, :expected_list}

  defp config(opts) do
    :factory
    |> Application.get_env(__MODULE__, [])
    |> Keyword.merge(opts)
    |> Keyword.put_new(:url, @url)
    |> Keyword.put_new(:model, @model)
    |> Keyword.put_new(:dimensions, @dimensions)
    |> Keyword.put_new(:keep_alive, @keep_alive)
    |> Keyword.put_new(:receive_timeout, @receive_timeout)
  end

  defp request(url, texts, config, opts) do
    body = %{
      "model" => Keyword.get(config, :model),
      "input" => texts,
      "truncate" => true,
      "keep_alive" => Keyword.get(config, :keep_alive)
    }

    req =
      [
        url: url <> "/api/embed",
        json: body,
        receive_timeout: Keyword.get(config, :receive_timeout)
      ]
      |> Keyword.merge(Keyword.take(opts, [:plug, :req]))
      |> Req.new()

    Req.post(req)
  end

  defp handle({:ok, %{status: 200, body: body}}, dimensions), do: extract(body, dimensions)

  defp handle({:ok, %{status: status, body: body}}, _dimensions),
    do: {:error, {:http, status, body}}

  defp handle({:error, reason}, _dimensions), do: {:error, reason}

  defp extract(%{"embeddings" => vectors}, dimensions) when is_list(vectors) do
    sizes = Enum.map(vectors, &length/1)

    if Enum.all?(sizes, &(&1 == dimensions)) do
      {:ok, vectors}
    else
      {:error, {:invalid_dimension, dimensions, sizes}}
    end
  end

  defp extract(_other, _dimensions), do: {:error, :invalid_response}
end
