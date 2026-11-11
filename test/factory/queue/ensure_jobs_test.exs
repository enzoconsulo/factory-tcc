defmodule Factory.Queue.EnsureJobsTest do
  @moduledoc """
  `Factory.Queue.Worker.ensure_jobs/2`: the invariant "a task in a transient state always has
  a job for the role that serves it", restored without a transition and without spending an
  attempt. Jobs are unique per `{task_id, role}`, so a second call changes nothing.
  """

  use Factory.DataCase, async: false
  use Oban.Testing, repo: Factory.Repo

  alias Factory.Projects.Project
  alias Factory.Queue.Worker
  alias Factory.Tasks.Task

  setup do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "ensure-#{System.unique_integer([:positive])}",
        path: "C:/tmp/ensure"
      })
      |> Repo.insert!()

    %{project: project}
  end

  defp task!(project, status) do
    Repo.insert!(%Task{
      project_id: project.id,
      code: "T-#{System.unique_integer([:positive])}",
      title: "t",
      status: status
    })
  end

  test "an in_progress task without a job gets the builder job, and a second call adds nothing",
       %{project: project} do
    task = task!(project, :in_progress)

    assert [%{id: id}] = Worker.ensure_jobs(project.id)
    assert id == task.id
    assert_enqueued(worker: Worker, args: %{task_id: task.id, role: "builder"})

    assert Worker.ensure_jobs(project.id) == []
    assert [_one] = all_enqueued(worker: Worker, args: %{task_id: task.id})
    assert Repo.get!(Task, task.id).status == :in_progress
  end

  test "each transient status gets the job of its role; ready and done get none",
       %{project: project} do
    testing = task!(project, :in_testing)
    review = task!(project, :in_review)
    ready = task!(project, :ready)
    done = task!(project, :done)

    ids = project.id |> Worker.ensure_jobs() |> Enum.map(& &1.id) |> Enum.sort()
    assert ids == Enum.sort([testing.id, review.id])
    assert_enqueued(worker: Worker, args: %{task_id: testing.id, role: "verifier"})
    assert_enqueued(worker: Worker, args: %{task_id: review.id, role: "reviewer"})
    assert [] = all_enqueued(worker: Worker, args: %{task_id: ready.id})
    assert [] = all_enqueued(worker: Worker, args: %{task_id: done.id})
  end

  test "a task whose job is already enqueued is left alone", %{project: project} do
    task = task!(project, :in_testing)
    {:ok, _job} = Oban.insert(Worker.new_job(task.id, :verifier))

    assert Worker.ensure_jobs(project.id) == []
    assert [_one] = all_enqueued(worker: Worker, args: %{task_id: task.id})
  end

  test "the project filter leaves other projects alone; :all covers every project",
       %{project: project} do
    other =
      %Project{}
      |> Project.changeset(%{name: "other-#{System.unique_integer([:positive])}", path: "C:/o"})
      |> Repo.insert!()

    mine = task!(project, :in_progress)
    theirs = task!(other, :in_progress)

    assert [%{id: id}] = Worker.ensure_jobs(project.id)
    assert id == mine.id
    assert [] = all_enqueued(worker: Worker, args: %{task_id: theirs.id})

    assert [%{id: id2}] = Worker.ensure_jobs(:all)
    assert id2 == theirs.id
  end
end
