defmodule Factory.Catalog.LeversTest do
  @moduledoc """
  FAB-707.23: the levers that make the agent use the catalog index. Here: the switch itself,
  L2 (the doctrine line) and `Selection.for_path/3` (what L3 asks). L1 is in
  `Factory.DispatchLeversTest`, L3 in `Factory.Tools.CatalogHintTest`.
  """

  use ExUnit.Case, async: false

  alias Factory.Catalog.Levers
  alias Factory.Catalog.Selection
  alias Factory.Projects.Project
  alias Factory.Queue.Worker
  alias Factory.Tasks.Task, as: TaskSchema

  @line "Before working on files or tasks that match an index entry, call `catalog(id)` and follow it."

  describe "Levers.enabled/1" do
    test "opts[:levers] wins, the application config is the default, none is the fallback" do
      assert Levers.enabled(levers: [:l1]) == [:l1]
      assert Levers.on?(:l2, levers: [:l2])
      refute Levers.on?(:l1, levers: [:l2])

      old = Application.get_env(:factory, :catalog_levers, [])
      on_exit(fn -> Application.put_env(:factory, :catalog_levers, old) end)

      Application.put_env(:factory, :catalog_levers, [:l3])
      assert Levers.enabled([]) == [:l3]
      assert Levers.enabled(levers: []) == []
    end
  end

  describe "L2 - the doctrine line" do
    for domain <- [nil, "software", "presentation"], role <- [:builder, :verifier, :reviewer] do
      test "#{inspect(domain)} #{role}: the line is there with the lever, absent without it" do
        task = %TaskSchema{project: %Project{domain: unquote(domain)}}

        with_line = Worker.doctrine_for(task, unquote(role), levers: [:l2])
        without = Worker.doctrine_for(task, unquote(role), levers: [:l1, :l3])

        assert with_line =~ @line
        refute without =~ "catalog(id)"
        assert String.starts_with?(with_line, String.trim_trailing(without))
      end
    end

    test "only builder, verifier and reviewer are roles of doctrine_for/3" do
      task = %TaskSchema{project: %Project{domain: nil}}
      assert_raise KeyError, fn -> Worker.doctrine_for(task, :planner, levers: [:l2]) end
    end
  end

  describe "Selection.for_path/3" do
    test "an area glob matches the path, active entries only" do
      assert Selection.for_path("src/App.tsx", []) == [
               "interface",
               "visual-craft",
               "a11y-wcag",
               "motion-ui"
             ]

      assert Selection.for_path("./src/App.tsx", []) == [
               "interface",
               "visual-craft",
               "a11y-wcag",
               "motion-ui"
             ]

      assert Selection.for_path("priv/repo/migrations/1_x.exs", []) == [
               "sql-ecto",
               "postgres-performance"
             ]

      assert Selection.for_path("src/x.js", []) == []
    end

    test "the project stack brings the entries whose labels intersect it" do
      assert Selection.for_path("src/x.js", ["node"]) == ["node-core"]

      assert Selection.for_path("src/App.tsx", ["node"]) == [
               "interface",
               "visual-craft",
               "a11y-wcag",
               "motion-ui",
               "node-core"
             ]

      assert Selection.for_path("src/x.js", ["no-such-label"]) == []
    end
  end
end
