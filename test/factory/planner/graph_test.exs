defmodule Factory.Planner.GraphTest do
  @moduledoc """
  The shape of a plan graph and the edges that have no file behind them. Pure: the tasks are
  the maps of the plan JSON.
  """

  use ExUnit.Case, async: true

  alias Factory.Planner.Graph

  doctest Factory.Planner.Graph

  defp task(id, opts \\ []) do
    %{
      "id" => id,
      "areas" => Keyword.get(opts, :areas, ["lib/f#{id}.ex"]),
      "dependencies" => Keyword.get(opts, :deps, []),
      "reads" => Keyword.get(opts, :reads, [])
    }
  end

  # `sizes` is the width of each level; every task depends on the first task of the level above.
  defp layered(sizes) do
    {tasks, _next, _above} =
      Enum.reduce(sizes, {[], 1, nil}, fn size, {acc, next, above} ->
        ids = Enum.to_list(next..(next + size - 1))
        deps = if above, do: [above], else: []
        {acc ++ Enum.map(ids, &task(&1, deps: deps)), next + size, hd(ids)}
      end)

    tasks
  end

  describe "shape/1" do
    test "a chain of 9 is as deep as it is long" do
      tasks = for id <- 1..9, do: task(id, deps: if(id > 1, do: [id - 1], else: []))

      assert %{tasks: 9, width: 1, depth: 9, speedup: 1.0} = Graph.shape(tasks)
    end

    test "one foundation, seven independents and one integration make three levels" do
      tasks =
        [task(1)] ++
          for(id <- 2..8, do: task(id, deps: [1])) ++ [task(9, deps: Enum.to_list(2..8))]

      assert %{tasks: 9, width: 7, depth: 3, speedup: 3.0} = Graph.shape(tasks)
    end

    test "the q11-salon-1 graph (widths 2-2-3-4-3-4-2-1-1)" do
      tasks = layered([2, 2, 3, 4, 3, 4, 2, 1, 1])

      assert %{tasks: 22, width: 4, depth: 9, speedup: 2.44} = Graph.shape(tasks)
    end

    test "no tasks, no shape" do
      assert %{tasks: 0, width: 0, depth: 0, speedup: +0.0} = Graph.shape([])
    end
  end

  describe "unjustified_edges/1" do
    test "an edge between disjoint areas with no read is listed; the same edge with reads is not" do
      bare = [task(1), task(2, deps: [1])]
      assert [{2, 1}] = Graph.unjustified_edges(bare)

      read = [task(1), task(2, deps: [1], reads: ["lib/f1.ex"])]
      assert [] = Graph.unjustified_edges(read)
    end

    test "sharing an area justifies the edge" do
      tasks = [task(1, areas: ["lib/a.ex"]), task(2, areas: ["lib/a.ex"], deps: [1])]
      assert [] = Graph.unjustified_edges(tasks)
    end

    test "the edge to the owner of _management/ci.json is exempt" do
      tasks = [task(1, areas: ["_management/ci.json"]), task(2, deps: [1])]
      assert [] = Graph.unjustified_edges(tasks)
    end
  end

  describe "hub_files/1" do
    test "a path in the areas of 3 or more tasks" do
      tasks = [
        task(1, areas: ["package.json", "a.js"]),
        task(2, areas: ["package.json"]),
        task(3, areas: ["package.json"]),
        task(4, areas: ["b.js"]),
        task(5, areas: ["b.js"])
      ]

      assert [{"package.json", [1, 2, 3]}] = Graph.hub_files(tasks)
    end
  end

  describe "chains/1" do
    test "a maximal run of 3 or more where each link has one dependent" do
      tasks = [
        task(1),
        task(2, deps: [1]),
        task(3, deps: [2]),
        task(4, deps: [3]),
        task(5)
      ]

      assert [[1, 2, 3, 4]] = Graph.chains(tasks)
    end

    test "a fan-out is not a chain" do
      tasks = [task(1), task(2, deps: [1]), task(3, deps: [1]), task(4, deps: [2])]
      assert [] = Graph.chains(tasks)
    end

    test "two linked tasks are too short" do
      assert [] = Graph.chains([task(1), task(2, deps: [1])])
    end
  end

  describe "missing_edges/1" do
    test "reading a file another task owns, with no path to it" do
      tasks = [task(1, areas: ["lib/a.ex"]), task(2, reads: ["lib/a.ex"])]
      assert [{2, 1}] = Graph.missing_edges(tasks)
    end

    test "a path, direct or transitive, makes it satisfied" do
      tasks = [
        task(1, areas: ["lib/a.ex"]),
        task(2, deps: [1]),
        task(3, deps: [2], reads: ["lib/a.ex"])
      ]

      assert [] = Graph.missing_edges(tasks)
    end
  end

  describe "contract_faults/1" do
    defp readers(owners) do
      for(id <- owners, do: task(id, areas: ["lib/a.ex"])) ++
        [task(8, reads: ["lib/a.ex"]), task(9, reads: ["lib/a.ex"])]
    end

    test "a file two tasks read and nobody writes" do
      assert [{"lib/a.ex", [8, 9], []}] = Graph.contract_faults(readers([]))
    end

    test "a file two tasks read and two tasks write" do
      assert [{"lib/a.ex", [8, 9], [1, 2]}] = Graph.contract_faults(readers([1, 2]))
    end

    test "one writer is the contract; one reader is not a fan" do
      assert [] = Graph.contract_faults(readers([1]))
      assert [] = Graph.contract_faults([task(8, reads: ["lib/a.ex"])])
    end

    test "a file of the factory needs no owner" do
      tasks = for id <- 1..2, do: task(id, reads: ["_management/MAPA.md"])
      assert [] = Graph.contract_faults(tasks)
    end
  end

  describe "shared_without_path/1" do
    test "the same area in two tasks with no path between them" do
      tasks = [task(1, areas: ["lib/a.ex"]), task(2, areas: ["lib/a.ex"])]
      assert [{1, 2, "lib/a.ex"}] = Graph.shared_without_path(tasks)
    end

    test "a path between them, direct or not, is enough" do
      tasks = [
        task(1, areas: ["lib/a.ex"]),
        task(2, deps: [1]),
        task(3, areas: ["lib/a.ex"], deps: [2])
      ]

      assert [] = Graph.shared_without_path(tasks)
    end
  end

  describe "missing_edges/2: a read between two writers (FAB-407.13)" do
    test "a: the reader the second writer already waits, with the first writer before it" do
      tasks = [
        task(1, areas: ["F"]),
        task(3, reads: ["F"], deps: [1]),
        task(10, areas: ["F"], deps: [3])
      ]

      assert [] = Graph.missing_edges(tasks)
    end

    test "b: a reader with no earlier version of the file still closes the cycle" do
      tasks = [task(3, reads: ["F"]), task(10, areas: ["F"], deps: [3])]
      assert [{3, 10}] = Graph.missing_edges(tasks)
      assert [{3, 10}] = Graph.missing_edges(tasks, tmp_tree())
    end

    test "c: the file already in the project tree is the earlier version" do
      root = tmp_tree()
      File.write!(Path.join(root, "F"), "")
      tasks = [task(3, reads: ["F"]), task(10, areas: ["F"], deps: [3])]

      assert [] = Graph.missing_edges(tasks, root)
    end

    test "d: every file read must have an earlier version" do
      tasks = [
        task(1, areas: ["F"]),
        task(3, reads: ["F", "G"], deps: [1]),
        task(10, areas: ["F", "G"], deps: [3])
      ]

      assert [{3, 10}] = Graph.missing_edges(tasks, tmp_tree())
    end

    test "e: with no order between reader and writer the edge is born" do
      tasks = [
        task(1, areas: ["F"]),
        task(3, reads: ["F"], deps: [1]),
        task(10, areas: ["F"])
      ]

      assert {3, 10} in Graph.missing_edges(tasks)
    end
  end

  describe "foundation_edges/2: in a first plan everything waits for the foundation (FAB-407.13)" do
    @ci "_management/ci.json"

    defp first_plan,
      do: [task(1, areas: [@ci]), task(2, areas: ["docs/a.md"]), task(3, deps: [1])]

    test "h: the document task with no dependency waits for the owner of ci.json" do
      assert [{2, 1}] = Graph.foundation_edges(first_plan(), tmp_tree())
    end

    test "j: with ci.json already in the tree, or no tree, there is no foundation" do
      root = tmp_tree()
      File.mkdir_p!(Path.join(root, "_management"))
      File.write!(Path.join(root, @ci), "{}")

      assert [] = Graph.foundation_edges(first_plan(), root)
      assert [] = Graph.foundation_edges(first_plan(), nil)
    end

    test "k: no owner of ci.json, or two owners with no dependency, is no guess" do
      no_owner = [task(1), task(2), task(3, deps: [1])]
      two_owners = [task(1, areas: [@ci]), task(2, areas: [@ci]), task(3)]

      assert [] = Graph.foundation_edges(no_owner, tmp_tree())
      assert [] = Graph.foundation_edges(two_owners, tmp_tree())
    end
  end

  defp tmp_tree do
    root = Path.join(System.tmp_dir!(), "graph-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    root
  end
end
