defmodule Factory.Embedder.OllamaTest do
  @moduledoc """
  Tests the Ollama adapter without touching `127.0.0.1:11434`: the HTTP side uses `Req.Test`.
  """

  use ExUnit.Case, async: true

  alias Factory.Embedder.Ollama

  @url "https://example.test"

  defp vector(value), do: List.duplicate(value, 768)

  describe "batch, with an HTTP stub" do
    test "makes ONE POST to /api/embed with the whole batch, model, truncate and keep_alive" do
      vectors = [vector(0.1), vector(0.2)]

      stub = fn conn ->
        assert conn.method == "POST"
        assert conn.request_path == "/api/embed"

        {:ok, body, conn} = Plug.Conn.read_body(conn)
        decoded = Jason.decode!(body)

        assert decoded["model"] == "embeddinggemma"
        assert decoded["truncate"] == true
        assert decoded["keep_alive"] == "10m"

        assert decoded["input"] == [
                 "title: none | text: one",
                 "title: none | text: two"
               ]

        Req.Test.json(conn, %{"embeddings" => vectors})
      end

      assert {:ok, ^vectors} = Ollama.embed(["one", "two"], url: @url, plug: stub)
    end

    test "an empty batch returns an empty list without calling the network" do
      assert {:ok, []} = Ollama.embed([], url: @url)
    end
  end

  describe "per-type prefix" do
    test "embed/2 sends the document prefix" do
      stub = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body)["input"] == ["title: none | text: hello"]
        Req.Test.json(conn, %{"embeddings" => [vector(0.1)]})
      end

      assert {:ok, [_]} = Ollama.embed(["hello"], url: @url, plug: stub)
    end

    test "embed_query/2 sends the query prefix" do
      stub = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body)["input"] == ["task: search result | query: hello"]
        Req.Test.json(conn, %{"embeddings" => [vector(0.1)]})
      end

      assert {:ok, [_]} = Ollama.embed_query(["hello"], url: @url, plug: stub)
    end

    test "prefixes are configurable by option" do
      stub = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body)["input"] == ["other: hello"]
        Req.Test.json(conn, %{"embeddings" => [vector(0.1)]})
      end

      assert {:ok, [_]} =
               Ollama.embed(["hello"], url: @url, document_prefix: "other: ", plug: stub)
    end
  end

  describe "dimension" do
    test "a wrong dimension fails with a named error instead of storing a wrong-size vector" do
      stub = fn conn -> Req.Test.json(conn, %{"embeddings" => [List.duplicate(0.1, 10)]}) end

      assert {:error, {:invalid_dimension, 768, [10]}} =
               Ollama.embed(["one"], url: @url, plug: stub)
    end

    test "a dimension set by option changes the expected size" do
      stub = fn conn -> Req.Test.json(conn, %{"embeddings" => [List.duplicate(0.1, 10)]}) end

      assert {:ok, [_]} = Ollama.embed(["one"], url: @url, dimensions: 10, plug: stub)
    end
  end

  describe "configuration and defaults" do
    test "with no configuration, dimensions/0 is 768" do
      assert Ollama.dimensions() == 768
    end

    test "without a url option, uses the default http://127.0.0.1:11434" do
      # No plug: falls through to the global Factory.NoNetwork stub, which raises.
      assert_raise RuntimeError, ~r/127\.0\.0\.1.*\/api\/embed/, fn ->
        Ollama.embed(["one"], [])
      end
    end

    test "the default model is embeddinggemma" do
      stub = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body)["model"] == "embeddinggemma"
        Req.Test.json(conn, %{"embeddings" => [vector(0.1)]})
      end

      assert {:ok, [_]} = Ollama.embed(["one"], url: @url, plug: stub)
    end

    test "options override model, url and dimensions" do
      stub = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        assert Jason.decode!(body)["model"] == "other-model"
        Req.Test.json(conn, %{"embeddings" => [vector(0.5)]})
      end

      assert {:ok, [v]} =
               Ollama.embed(["one"],
                 url: @url,
                 model: "other-model",
                 dimensions: 768,
                 plug: stub
               )

      assert length(v) == 768
    end
  end

  describe "errors" do
    test "a response without embeddings fails with a named error" do
      stub = fn conn -> Req.Test.json(conn, %{"something" => "wrong"}) end

      assert {:error, :invalid_response} = Ollama.embed(["one"], url: @url, plug: stub)
    end

    test "an HTTP error comes back named, with the status" do
      stub = fn conn -> conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "x"}) end

      assert {:error, {:http, 500, _}} = Ollama.embed(["one"], url: @url, plug: stub)
    end

    test "a transport error comes back named" do
      stub = fn conn -> Req.Test.transport_error(conn, :econnrefused) end

      assert {:error, %Req.TransportError{reason: :econnrefused}} =
               Ollama.embed(["one"], url: @url, plug: stub)
    end

    test "a batch with a non-string returns a named error" do
      assert {:error, :text_not_a_string} = Ollama.embed(["ok", 42], url: @url)
    end

    test "a non-list argument returns a named error" do
      assert {:error, :expected_list} = Ollama.embed("not a list", [])
    end
  end

  describe "the contract" do
    test "Ollama implements the Factory.Embedder behaviour" do
      behaviours =
        Ollama.module_info(:attributes)
        |> Keyword.get_values(:behaviour)
        |> List.flatten()

      assert Factory.Embedder in behaviours
    end

    test "the embed/1 callback delegates to embed/2 with empty options" do
      # Reaches the Factory.NoNetwork stub with the default url.
      assert_raise RuntimeError, ~r/127\.0\.0\.1\/api\/embed/, fn ->
        Ollama.embed(["one"])
      end
    end
  end
end
