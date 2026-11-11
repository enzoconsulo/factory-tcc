defmodule Factory.Tasks.AreaPathTest do
  use ExUnit.Case, async: true

  alias Factory.Tasks.AreaPath

  doctest Factory.Tasks.AreaPath

  test "overlap is symmetric: a directory and what is below it" do
    assert AreaPath.overlap?("lib/", "lib/a.ex")
    assert AreaPath.overlap?("lib/a.ex", "lib/")
    refute AreaPath.overlap?("lib/a.ex", "lib/b.ex")
    refute AreaPath.overlap?("lib", "library")
  end

  test "disjoint?/2 compares every pair" do
    refute AreaPath.disjoint?(["a.ex", "lib/"], MapSet.new(["lib/b.ex"]))
    assert AreaPath.disjoint?(["a.ex"], MapSet.new(["lib/b.ex"]))
  end
end
