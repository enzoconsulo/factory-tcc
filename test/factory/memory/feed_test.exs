defmodule Factory.Memory.FeedTest do
  @moduledoc """
  `Feed.run/2` reads a project's history files and ingests them; it never raises, so memory
  can only add to a dispatch.
  """

  use Factory.DataCase, async: false

  alias Factory.Embedder.Fake
  alias Factory.Memory.Feed
  alias Factory.Projects.Project

  defmodule FailingEmbedder do
    @moduledoc false
    @behaviour Factory.Embedder

    @impl true
    def dimensions, do: Fake.dimensions()

    @impl true
    def embed(_texts), do: raise("embedder down")
  end

  defp project!(root) do
    %Project{}
    |> Project.changeset(%{name: "feed-#{System.unique_integer([:positive])}", path: root})
    |> Repo.insert!()
  end

  defp root! do
    root = Path.join(System.tmp_dir!(), "feed-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "_management/tasks"))
    on_exit(fn -> File.rm_rf(root) end)
    root
  end

  test "ingests tasks and management files, and a second pass changes nothing" do
    root = root!()

    File.write!(
      Path.join(root, "_management/tasks/T-001-a.md"),
      "# T-001\n\n## Decision\n\nuse ISO-8601\n"
    )

    File.write!(Path.join(root, "_management/DECISIONS.md"), "# Decisions\n\n## 1\n\nPostgres\n")

    project = project!(root)

    assert %{inserted: 4, embedder_calls: 1} = Feed.run(project)
    assert %{inserted: 0, updated: 0, unchanged: 4, embedder_calls: 0} = Feed.run(project)

    File.write!(Path.join(root, "_management/DECISIONS.md"), "# Decisions\n\n## 1\n\nSQLite\n")
    assert %{inserted: 0, updated: 1, unchanged: 3} = Feed.run(project)
  end

  test "a project with no history files ingests nothing" do
    assert %{inserted: 0, embedder_calls: 0} = Feed.run(project!(root!()))
  end

  test "an embedder failure is returned, not raised" do
    root = root!()
    File.write!(Path.join(root, "_management/DECISIONS.md"), "# D\n\nx\n")

    assert {:error, %RuntimeError{}} = Feed.run(project!(root), embedder: FailingEmbedder)
  end
end
