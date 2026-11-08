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
    # Which labels the real catalog covers: read from the entries' `labels` field.
    defp covered_labels do
      Catalog.list() |> Enum.flat_map(&Catalog.labels/1) |> MapSet.new()
    end

    test "the catalog declares the labels of the React and Elixir entries" do
      labels = MapSet.new(~w(react typescript elixir phoenix liveview))
      assert MapSet.subset?(labels, covered_labels())
    end

    # Area entries, the audit and the role-planner entries are injected by area, milestone or phase.
    @not_by_stack ~w(a11y-wcag postgres-performance api-design design-system web-security-owasp interface sql-ecto security-audit product-capability requirements-stories user-personas)

    test "every entry that is injected by stack has a label the stack can emit" do
      reachable = Stack.reachable_labels()

      unreachable =
        for entry <- Catalog.list(),
            entry.id not in @not_by_stack,
            not Enum.any?(Catalog.labels(entry), &MapSet.member?(reachable, &1)),
            do: entry.id

      assert unreachable == []
    end

    test "a request naming Go, FastAPI, Rust, or Playwright reaches its entry" do
      cases = [
        {"A service written in Go", "api", "go", "go-core"},
        {"An API in FastAPI", "api", "fastapi", "python-fastapi"},
        {"A tool in Rust", "cli", "rust", "rust-core"},
        {"E2E tests with Playwright", "web", "playwright", "playwright-e2e"}
      ]

      for {request, type, label, id} <- cases do
        proposal = %{type: type, stack: [], deviation: nil}
        assert {:ok, result} = Stack.resolve(request, proposal)
        assert label in result.labels, "#{request}: #{inspect(result.labels)}"
        assert id in Catalog.Selection.for_project(result.labels), "#{request}: #{id}"
      end
    end

    test "a request naming Expo or React Native reaches `expo-react-native` and replaces the web front end" do
      for request <- ["A mobile app in Expo", "An app in React Native with Expo Router"] do
        proposal = %{type: "web", stack: [], deviation: nil}
        assert {:ok, result} = Stack.resolve(request, proposal)
        assert "expo-react-native" in Catalog.Selection.for_project(result.labels), request
        refute "vite" in result.labels
        refute "typescript" in result.labels
      end
    end

    test "a request naming Docker reaches the label, but the retired entry is never injected" do
      proposal = %{type: "api", stack: [], deviation: nil}
      assert {:ok, result} = Stack.resolve("Ship it with Docker", proposal)
      assert "docker" in result.labels
      refute "docker-compose" in Catalog.Selection.for_project(result.labels)
    end

    test "lowercase go is an ordinary word, not the language" do
      proposal = %{type: "cli", stack: [], deviation: nil}
      assert {:ok, result} = Stack.resolve("let's go build a tool", proposal)
      assert result.labels == ~w(node node-test)
    end

    test "each type's default path is covered by at least one catalog entry" do
      uncovered =
        for {type, labels} <- Stack.default_paths(),
            not Enum.any?(labels, &MapSet.member?(covered_labels(), &1)),
            do: type

      assert uncovered == []
    end
  end
end
