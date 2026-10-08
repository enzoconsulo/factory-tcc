defmodule Factory.Embedder.Service do
  @moduledoc """
  Embedding through a batched HTTP call to an external, configurable service (`:url`, `:model`,
  `:api_key`). It loads no model: it costs per call but weighs nothing on the machine running the
  factory.

  The HTTP contract is defined by this adapter: a `POST` to `:url` with body
  `%{"texts" => [...], "model" => model}`, expecting `%{"vectors" => [[float()]]}` in the same
  order as the input.

  Every returned vector is checked against `dimensions/0`; a mismatch returns
  `{:error, {:invalid_dimension, expected, sizes}}` instead of failing later in the database.

  `embed/2` accepts the configuration keys as options (`:url`, `:model`, `:api_key`, plus
  `Req.Test`'s `:plug`), overriding `Application.get_env(:factory, Factory.Embedder.Service)`;
  this is how tests stub the call.
  """

  @behaviour Factory.Embedder

  @dimensions 384

  @impl Factory.Embedder
  def dimensions, do: @dimensions

  @impl Factory.Embedder
  def embed(texts), do: embed(texts, [])

  @doc """
  Embeds with per-call options overriding the application config (`:url`, `:model`, `:api_key`,
  `:plug`, `:req`, `:receive_timeout`).
  """
  @spec embed([String.t()], keyword()) :: {:ok, [[float()]]} | {:error, term()}
  def embed([], _opts), do: {:ok, []}

  def embed(texts, opts) when is_list(texts) do
    if Enum.all?(texts, &is_binary/1) do
      config = config(opts)

      case Keyword.fetch(config, :url) do
        {:ok, url} -> url |> request(texts, config, opts) |> handle()
        :error -> {:error, :url_not_configured}
      end
    else
      {:error, :text_not_a_string}
    end
  end

  def embed(_other, _opts), do: {:error, :expected_list}

  defp config(opts) do
    :factory
    |> Application.get_env(__MODULE__, [])
    |> Keyword.merge(opts)
  end

  defp request(url, texts, config, opts) do
    body = %{"texts" => texts, "model" => Keyword.get(config, :model)}

    req =
      [url: url, json: body, headers: headers(config)]
      |> Keyword.merge(Keyword.take(opts, [:plug, :req, :receive_timeout]))
      |> Req.new()

    Req.post(req)
  end

  # The key is optional: a self-hosted service may not require one.
  defp headers(config) do
    case Keyword.get(config, :api_key) do
      key when is_binary(key) and key != "" -> [{"authorization", "Bearer #{key}"}]
      _ -> []
    end
  end

  defp handle({:ok, %{status: 200, body: body}}), do: extract(body)
  defp handle({:ok, %{status: status, body: body}}), do: {:error, {:http, status, body}}
  defp handle({:error, reason}), do: {:error, reason}

  defp extract(%{"vectors" => vectors}) when is_list(vectors) do
    sizes = Enum.map(vectors, &length/1)

    if Enum.all?(sizes, &(&1 == @dimensions)) do
      {:ok, vectors}
    else
      {:error, {:invalid_dimension, @dimensions, sizes}}
    end
  end

  defp extract(_other), do: {:error, :invalid_response}
end
