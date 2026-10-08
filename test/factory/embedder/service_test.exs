defmodule Factory.Embedder.ServiceTest do
  @moduledoc """
  Tests the HTTP adapter without network: the HTTP side uses `Req.Test`.
  """

  use ExUnit.Case, async: true

  alias Factory.Embedder
  alias Factory.Embedder.Service

  @url "https://example.test/embed"

  defp vector(value), do: List.duplicate(value, 384)

  describe "batch, with an HTTP stub" do
    test "embeds a batch and returns the vectors in the same order" do
      vectors = [vector(0.1), vector(0.2)]
      stub = fn conn -> Req.Test.json(conn, %{"vectors" => vectors}) end

      assert {:ok, ^vectors} = Service.embed(["one", "two"], url: @url, plug: stub)
    end

    test "an empty batch returns an empty list without calling the network" do
      assert {:ok, []} = Service.embed([], url: @url)
    end

    test "a wrong dimension fails with a named error instead of storing a wrong-size vector" do
      stub = fn conn -> Req.Test.json(conn, %{"vectors" => [List.duplicate(0.1, 10)]}) end

      assert {:error, {:invalid_dimension, 384, [10]}} =
               Service.embed(["one"], url: @url, plug: stub)
    end

    test "a response without vectors fails with a named error" do
      stub = fn conn -> Req.Test.json(conn, %{"something" => "wrong"}) end

      assert {:error, :invalid_response} = Service.embed(["one"], url: @url, plug: stub)
    end

    test "an HTTP error comes back named, with the status" do
      stub = fn conn -> conn |> Plug.Conn.put_status(500) |> Req.Test.json(%{"error" => "x"}) end

      assert {:error, {:http, 500, _}} = Service.embed(["one"], url: @url, plug: stub)
    end

    test "without a configured url returns a named error, without trying the network" do
      assert {:error, :url_not_configured} = Service.embed(["one"], [])
    end

    test "a batch with a non-string returns a named error" do
      assert {:error, :text_not_a_string} = Service.embed(["ok", 42], url: @url)
    end

    test "a non-list argument returns a named error" do
      assert {:error, :expected_list} = Service.embed("not a list", [])
    end
  end

  describe "credential" do
    test "a configured key goes in the Authorization header" do
      stub = fn conn ->
        assert ["Bearer secret"] = Plug.Conn.get_req_header(conn, "authorization")
        Req.Test.json(conn, %{"vectors" => [vector(0.3)]})
      end

      assert {:ok, [_]} = Service.embed(["one"], url: @url, api_key: "secret", plug: stub)
    end

    test "without a key there is no Authorization header" do
      stub = fn conn ->
        assert Plug.Conn.get_req_header(conn, "authorization") == []
        Req.Test.json(conn, %{"vectors" => [vector(0.3)]})
      end

      assert {:ok, [_]} = Service.embed(["one"], url: @url, plug: stub)
    end
  end

  describe "the contract" do
    test "dimensions returns 384" do
      assert Service.dimensions() == 384
    end

    test "Service implements the Factory.Embedder behaviour" do
      behaviours =
        Service.module_info(:attributes)
        |> Keyword.get_values(:behaviour)
        |> List.flatten()

      assert Factory.Embedder in behaviours
    end

    test "the embed/1 callback delegates to embed/2 with empty options" do
      assert Embedder.configured() == Factory.Embedder.Fake
      assert {:error, :url_not_configured} = Service.embed(["one"])
    end
  end
end
