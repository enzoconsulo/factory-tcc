defmodule Factory.StackTest do
  @moduledoc """
  The stack resolver is pure: a named technology binds and replaces its layer, an unspoken
  request follows the type's default path, a deviation needs a closed criterion plus a reason.
  """

  use ExUnit.Case, async: true

  alias Factory.Catalog
  alias Factory.Stack

  @cli %{type: "cli", stack: ~w(node node-test), deviation: nil}
  @web %{type: "web", stack: ~w(react typescript vite node fastify), deviation: nil}

  describe "resolve/2" do
    test "no technology named: the default path of the type, not fixed by the user" do
      assert {:ok, result} = Stack.resolve("a tool like Trello", @cli)
      assert result.labels == ~w(node node-test)
      assert result.fixed_by_user == false
      assert result.deviation == nil
    end

    test "a named technology binds and beats the proposal" do
      proposal = %{type: "api", stack: ~w(python), deviation: nil}

      assert {:ok, result} = Stack.resolve("an API in React and Elixir", proposal)
      assert result.fixed_by_user == true
      assert "react" in result.labels
      assert "elixir" in result.labels
    end

    test "naming React and Elixir replaces the front-end and back-end layers of `web`" do
      assert {:ok, result} = Stack.resolve("an app in React and Elixir", @web)
      assert result.labels == ~w(react elixir)
      refute "node" in result.labels
      refute "fastify" in result.labels
    end

    test "a named label that competes with no layer displaces nothing" do
      assert {:ok, result} = Stack.resolve("a CLI storing data in postgres", @cli)
      assert result.labels == ~w(postgres node node-test)
    end

    test "matches whole words only" do
      assert {:ok, result} = Stack.resolve("a reactor monitor", @cli)
      assert result.fixed_by_user == false
    end

    test "a proposal that differs from the default with a valid deviation is kept" do
      deviation = %{criterion: :platform, reason: "the client only runs on iOS"}
      proposal = %{type: "cli", stack: ~w(python), deviation: deviation}

      assert {:ok, result} = Stack.resolve("a tool", proposal)
      assert result.labels == ["python"]
      assert result.deviation == deviation
    end

    test "a deviation with a blank reason or an unknown criterion is dropped" do
      for deviation <- [
            %{criterion: :platform, reason: "  "},
            %{criterion: :taste, reason: "I like it"},
            nil
          ] do
        proposal = %{type: "cli", stack: ~w(python), deviation: deviation}

        assert {:ok, result} = Stack.resolve("a tool", proposal)
        assert result.labels == ~w(node node-test)
        assert result.deviation == nil
      end
    end

    test "unknown type with no technology named is an error; with one named it still resolves" do
      proposal = %{type: "mobile", stack: [], deviation: nil}

      assert Stack.resolve("an app", proposal) == {:error, :unknown_type}
      assert {:ok, %{labels: ["elixir"]}} = Stack.resolve("an app in Elixir", proposal)
    end

    test "Phoenix/Elixir is the default of no type" do
      for {_type, labels} <- Stack.default_paths() do
        refute Enum.any?(labels, &(&1 in ~w(elixir phoenix liveview)))
      end
    end
  end

  describe "invariant: the stack table against the specialist catalog" do
    # Which catalog entry covers which label. The catalog has no labels yet (FAB-707.12 adds
    # them); until then the map lives here. An entry id absent from the catalog is a failure.
    @covers %{
      "react" => "react-typescript",
      "typescript" => "react-typescript",
      "elixir" => "elixir-phoenix",
      "phoenix" => "elixir-phoenix",
      "liveview" => "elixir-phoenix"
    }

    # Types the table lists whose default path has no catalog entry TODAY. Declared and
    # closed: it must shrink as FAB-707.13 adds entries, and it fails if a type listed here
    # becomes covered (the list must not go stale).
    @declared_gaps ~w(api cli data deck document)

    test "every entry named in the cover map exists in the real catalog" do
      for id <- Map.values(@covers) do
        assert Catalog.get(id), "catalog has no entry `#{id}`"
      end
    end

    test "each type is covered or declared as a gap, never both" do
      problems =
        Enum.flat_map(Stack.default_paths(), fn {type, labels} ->
          covered? = Enum.any?(labels, &Map.has_key?(@covers, &1))
          declared? = type in @declared_gaps

          cond do
            covered? and declared? -> ["#{type}: declared as a gap but the catalog covers it"]
            not covered? and not declared? -> ["#{type}: no catalog coverage and no declared gap"]
            true -> []
          end
        end)

      assert problems == []
    end
  end
end
