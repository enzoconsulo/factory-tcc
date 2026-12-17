defmodule Factory.DoctrineScopeTest do
  @moduledoc """
  FAB-404.9: what the doctrines say about project-wide checks, `_management/` and the commit.

  A format check that looks at the whole project, posted as a criterion of a task with narrow
  `areas`, failed the task on files it could not touch (T-001c of loja-3d: 32 files, several of
  them in `_management/`, written by the factory). And the builder, asked for "the short hash of
  this task's commit", tried `git commit`, which the machine refuses, and reported it as a blocker.
  """

  use ExUnit.Case, async: true

  defp priv(path), do: File.read!(Application.app_dir(:factory, Path.join("priv", path)))

  # The paragraph (text between blank lines) that contains `needle`.
  defp paragraph(text, needle) do
    text |> String.split(~r/\n\s*\n/) |> Enum.find("", &String.contains?(&1, needle))
  end

  describe "planner.md" do
    test "a project-wide check is not a criterion of a task with narrow areas" do
      rule = paragraph(priv("doctrine/planner.md"), "project-wide")
      assert rule =~ "`tests`"
      assert rule =~ "foundation"
      assert rule =~ "format"
    end

    test "the foundation makes every formatter and linter ignore _management/" do
      rule = paragraph(priv("doctrine/planner.md"), ".prettierignore")
      assert rule =~ "`_management/`"
      assert rule =~ "ignore"
      assert rule =~ "criterion"
    end
  end

  describe "builder.md" do
    test "no longer asks for the hash of the task's commit" do
      builder = priv("doctrine/builder.md")
      refute builder =~ "short hash"
      refute builder =~ ~r/^- `commit`/m
    end

    test "says the machine commits and a refused git write is not a blocker" do
      commit = paragraph(priv("doctrine/builder.md"), "machine commits")
      assert commit =~ "`git commit`"
      assert commit =~ "blocker"
    end
  end

  describe "the scope blocker that needs a file (FAB-405.9)" do
    test "both tracks: name the files in `files:` and do not touch them this cycle" do
      for file <- ["doctrine/builder.md", "doctrine/generic/builder.md"] do
        doctrine = priv(file)
        assert doctrine =~ "`files: path, path`", "#{file} does not show the `files:` line"
        assert doctrine =~ ~r/do not touch/i, "#{file} does not say to leave the files alone"
        assert doctrine =~ "once", "#{file} does not say the grant happens once"
      end
    end
  end

  describe "Node specialists" do
    test "node-core and react-typescript name the ignore files with _management/" do
      for file <- ~w(specialists/node-core.md specialists/react-typescript.md) do
        line = paragraph(priv(file), ".prettierignore")
        assert line =~ "_management/", "#{file} does not name _management/ in the ignore files"
        assert line =~ "eslint.config", "#{file} does not name eslint.config"
      end
    end
  end
end
