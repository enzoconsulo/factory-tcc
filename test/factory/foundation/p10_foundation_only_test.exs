defmodule Factory.Foundation.P10FoundationOnlyTest do
  @moduledoc """
  P10 of the foundation proof — the foundation brake. The autopilot enabled with
  `foundation_only` on a plan of two layers launches the foundation, stops with
  `:foundation_done` when it is done, and leaves the second layer untouched.
  """

  use Factory.QueueWorkerCase, async: false

  import Factory.FoundationCase

  alias Factory.Autopilot.Server
  alias Factory.Tasks.Dependency
  alias Factory.Tasks.Task, as: TaskSchema

  @moduletag :foundation
  @moduletag :capture_log

  @tag foundation: {:p10, :any}
  @tag ecosystem: :any
  test "#{cell(:any, :p10)} foundation_only concludes the foundation, stops with " <>
         ":foundation_done and leaves the second layer as it was",
       %{project: project} do
    directory = base!("p10")

    first = task!(project, %{status: :ready, code: "T-001"})
    area!(first, "lib/first.ex")
    second = task!(project, %{status: :backlog, code: "T-002"})
    area!(second, "lib/second.ex")
    Repo.insert!(%Dependency{task_id: second.id, depends_on_id: first.id})

    {:ok, pid} =
      Server.start_link(
        project_id: project.id,
        dir: directory,
        name: nil,
        retry_ms: 60_000,
        reconcile_ms: 60_000
      )

    {:ok, public} = Server.enable(pid, 2.0, 10, foundation_only: true)
    assert public.foundation_only?
    assert :sys.get_state(pid).in_flight == MapSet.new([first.id])

    first |> TaskSchema.changeset(%{status: :done}) |> Repo.update!()

    Factory.Events.dispatch_stop(%{
      task_id: first.id,
      outcome: :end_turn,
      turns: 1,
      spent_usd: 0.4
    })

    stopped = Server.state(pid)
    refute stopped.enabled?
    assert stopped.stop_reason == :foundation_done
    untouched = Repo.get!(TaskSchema, second.id)
    assert untouched.status in [:backlog, :ready]
    assert untouched.attempts == 0
    refute_enqueued(worker: Factory.Queue.Worker, args: %{task_id: second.id})

    record!(:p10, :any, :double)
  end
end
