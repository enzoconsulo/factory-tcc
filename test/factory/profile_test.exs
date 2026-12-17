defmodule Factory.ProfileTest do
  @moduledoc """
  The profile is derived by code from files on disk: stack from markers, proof command from
  `ci.json`, conventions from the guide and the map. Missing sources leave empty fields.
  """

  use ExUnit.Case, async: true

  alias Factory.Profile

  setup do
    root = Path.join(System.tmp_dir!(), "profile-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "_management"))
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp put(root, relative, content), do: File.write!(Path.join(root, relative), content)

  test "an empty directory has an empty profile and an empty block", %{root: root} do
    assert Profile.derive(root) == %{stack: [], proof: nil, conventions: [], block: ""}
  end

  test "a missing directory does not raise" do
    assert %{stack: [], block: ""} = Profile.derive("/no/such/dir-#{System.unique_integer()}")
  end

  describe "stack" do
    test "mix.exs with phoenix", %{root: root} do
      put(root, "mix.exs", "defp deps, do: [{:phoenix, \"~> 1.7\"}]")
      assert Profile.derive(root).stack == ["elixir", "phoenix"]
    end

    test "mix.exs without phoenix", %{root: root} do
      put(root, "mix.exs", "defp deps, do: []")
      assert Profile.derive(root).stack == ["elixir"]
    end

    test "package.json with react and typescript", %{root: root} do
      put(root, "package.json", ~s({"dependencies": {"react": "1", "typescript": "5"}}))
      assert Profile.derive(root).stack == ["node", "react", "typescript"]
    end

    test "python markers and the mix of ecosystems, sorted", %{root: root} do
      put(root, "pyproject.toml", "")
      put(root, "package.json", "{}")
      assert Profile.derive(root).stack == ["node", "python"]
    end

    test "pandas and a notebook dependency in pyproject.toml or requirements.txt (FAB-707.17)", %{
      root: root
    } do
      put(root, "pyproject.toml", ~s([project]
dependencies = ["pandas>=2.2", "jupyterlab"]
))
      assert Profile.derive(root).stack == ["jupyter", "pandas", "python"]

      File.rm!(Path.join(root, "pyproject.toml"))
      put(root, "requirements.txt", "Pandas==2.2.3
ipykernel
")
      assert Profile.derive(root).stack == ["jupyter", "pandas", "python"]

      put(root, "requirements.txt", "notebook>=7
")
      assert Profile.derive(root).stack == ["jupyter", "python"]
    end

    test "the word notebook in a description is not a notebook stack", %{root: root} do
      put(root, "pyproject.toml", ~s([project]
description = "a notebook for the shop"
dependencies = ["requests"]
))
      assert Profile.derive(root).stack == ["python"]
    end

    test "python-pptx gives the python-pptx and pptx labels", %{root: root} do
      put(root, "requirements.txt", "python-pptx==1.0.2
")
      assert Profile.derive(root).stack == ["pptx", "python", "python-pptx"]
    end
  end

  describe "proof" do
    test "the tests stage command, with the fast battery when declared", %{root: root} do
      put(root, "_management/ci.json", ~s({
        "stages": [{"name": "format", "command": "mix format"},
                   {"name": "tests", "command": "mix test"}],
        "includes_suite": ["mix factory.ci", "mix factory.ci --fast"]
      }))

      assert Profile.derive(root).proof == "mix test (full battery: mix factory.ci --fast)"
    end

    test "only the tests stage", %{root: root} do
      put(root, "_management/ci.json", ~s({"stages": [{"name": "tests", "command": "npm test"}]}))
      assert Profile.derive(root).proof == "npm test"
    end

    test "no tests stage, or broken JSON: nil", %{root: root} do
      put(root, "_management/ci.json", ~s({"stages": [{"name": "lint", "command": "x"}]}))
      assert Profile.derive(root).proof == nil

      put(root, "_management/ci.json", "not json")
      assert Profile.derive(root).proof == nil
    end
  end

  describe "conventions" do
    test "guide sections and the module count of the map", %{root: root} do
      put(root, "_management/GUIDE.md", "# Guide\n\n## Already exists - do not reinvent\n")
      put(root, "_management/MAP.md", "## Modules\n\n### `A`\n\n### `B`\n")

      assert Profile.derive(root).conventions ==
               [~s(GUIDE.md has the section "already exists"), "MAP.md indexes 2 modules"]
    end

    test "never more than 3", %{root: root} do
      put(root, "_management/GUIDE.md", "## Already exists\n## Known pitfalls\n")
      put(root, "_management/MAP.md", "")
      assert length(Profile.derive(root).conventions) == 3
    end
  end

  describe "block" do
    test "is deterministic and carries the three lines", %{root: root} do
      put(root, "mix.exs", "")
      put(root, "_management/ci.json", ~s({"stages": [{"name": "tests", "command": "mix test"}]}))

      first = Profile.derive(root).block
      assert first == Profile.derive(root).block

      assert first ==
               "stack: elixir\nproof: mix test\nconventions: none read"
    end

    test "fills in the empty fields without inventing", %{root: root} do
      put(root, "mix.exs", "")

      assert Profile.derive(root).block ==
               "stack: elixir\nproof: none declared\nconventions: none read"
    end

    test "is cut at 150 words", %{root: root} do
      commands = Enum.map_join(1..300, " ", &"w#{&1}")

      put(
        root,
        "_management/ci.json",
        ~s({"stages": [{"name": "tests", "command": "#{commands}"}]})
      )

      assert root |> Profile.derive() |> Map.fetch!(:block) |> String.split() |> length() == 150
    end
  end
end
