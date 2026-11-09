defmodule Factory.DispatchEnvTest do
  @moduledoc """
  `config :factory, :dispatch_entries` (FAB-707.17): the default of `opts[:entries]`. Not async:
  it changes the application env, which is global.
  """

  use Factory.DataCase, async: false

  alias Factory.Dispatch
  alias Factory.Projects.Project
  alias Factory.Tasks.Task

  setup do
    previous = Application.fetch_env(:factory, :dispatch_entries)

    on_exit(fn ->
      case previous do
        {:ok, value} -> Application.put_env(:factory, :dispatch_entries, value)
        :error -> Application.delete_env(:factory, :dispatch_entries)
      end
    end)

    project =
      %Project{}
      |> Project.changeset(%{
        name: "env-#{System.unique_integer([:positive])}",
        path: System.tmp_dir!(),
        stack: ["elixir"]
      })
      |> Repo.insert!()

    task =
      %Task{}
      |> Task.changeset(%{project_id: project.id, code: "T-001", title: "x"})
      |> Repo.insert!()
      |> Repo.preload([:project, :areas])

    %{task: task}
  end

  test "the config default is :default and injects the stack entries", %{task: task} do
    assert Application.fetch_env!(:factory, :dispatch_entries) == :default
    assert Dispatch.entries(task, gap: :none) != []
  end

  test "dispatch_entries: :none in the env injects nothing", %{task: task} do
    Application.put_env(:factory, :dispatch_entries, :none)

    assert Dispatch.entries(task, role: :builder) == []
  end

  test "the explicit opts[:entries] wins over the env", %{task: task} do
    Application.put_env(:factory, :dispatch_entries, :none)
    assert Dispatch.entries(task, entries: ["interface"]) == ["interface"]

    Application.put_env(:factory, :dispatch_entries, :default)
    assert Dispatch.entries(task, entries: :none) == []
  end
end
