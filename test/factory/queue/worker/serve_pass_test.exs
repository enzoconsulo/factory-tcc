defmodule Factory.Queue.Worker.ServePassTest do
  @moduledoc """
  R-Z35: the task that has `_management/ci.json` in its areas (the foundation and the correctives
  that receive it) proves, in the verifier's mechanical pass, that the `serve` stage starts the
  app; the app goes up ONCE per pass.
  """

  use Factory.QueueWorkerCase, async: false

  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Task, as: TaskSchema

  @ci "_management/ci.json"
  @opts [probe_ms: 50, stop_wait_ms: 500]

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  # A `serve` stage whose app appends a line to `starts.txt` at each start, then answers or exits 1.
  defp serve!(root, answers?) do
    starts = Path.join(root, "starts.txt")
    port = free_port()

    listen =
      if answers?,
        do: "require('http').createServer((q, s) => s.end('ok')).listen(#{port}, '127.0.0.1');",
        else: "console.log('boom'); process.exit(1);"

    write(
      root,
      "serve.js",
      "require('fs').appendFileSync(#{Jason.encode!(starts)}, 'up\\n');" <> listen
    )

    stage = %{"name" => "serve", "command" => "node serve.js", "port" => port}
    write(root, @ci, Jason.encode!(%{"stages" => [stage]}))
    starts
  end

  defp starts(path) do
    case File.read(path) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      {:error, _} -> 0
    end
  end

  defp pass(root, areas, title \\ nil, needs_app? \\ false) do
    attrs = %{status: :in_testing, attempts: 0}
    task = task!(project_at!(root), if(title, do: Map.put(attrs, :title, title), else: attrs))
    Enum.each(areas, &area!(task, &1))

    if needs_app? do
      %Criterion{}
      |> Criterion.changeset(%{
        task_id: task.id,
        text: "it answers",
        command: "node -e 0",
        level: :executed,
        needs_app: true
      })
      |> Repo.insert!()
    end

    task = TaskSchema |> Repo.get!(task.id) |> Repo.preload([:project, :areas, :criteria])
    MechanicalPass.mechanical_pass(task, :verifier, @opts)
  end

  defp listed({:retried, _note, results, _opts}), do: results
  defp listed(results), do: results

  defp serve_results(results),
    do: results |> listed() |> Enum.filter(&(&1.command == "the serve stage"))

  test "a: the app that exits before its port opens fails a delivery criterion, with its output" do
    root = git_root!()
    starts = serve!(root, false)

    assert [%{state: :failed, class: :delivery, implicit: true, output: output}] =
             root |> pass([@ci]) |> serve_results()

    assert output =~ "boom"
    assert starts(starts) == 1
  end

  test "b: the app that answers adds no criterion" do
    root = git_root!()
    starts = serve!(root, true)

    assert [] = root |> pass([@ci]) |> serve_results()
    assert starts(starts) == 1
  end

  test "c: no serve stage is a note, never a failure" do
    root = git_root!()

    write(
      root,
      @ci,
      Jason.encode!(%{"stages" => [%{"name" => "lint", "command" => "node -e 0"}]})
    )

    assert {:retried, note, results, _opts} = pass(root, [@ci])
    assert note =~ "serve"
    assert serve_results(results) == []
    refute Enum.any?(results, &(&1.state == :failed))
  end

  test "d: a task without ci.json in its areas never starts the app" do
    root = git_root!()
    starts = serve!(root, false)

    assert [] = root |> pass(["lib/a.ex"]) |> serve_results()
    assert starts(starts) == 0
  end

  test "e: the corrective of `the app does not start` (ci.json in its areas) is held to it" do
    root = git_root!()
    serve!(root, false)

    assert [%{state: :failed}] =
             root |> pass(["lib/a.ex", @ci], "P1 fix: the app does not start") |> serve_results()
  end

  test "f: a needs_app criterion already put the app up: ONE start in the pass" do
    root = git_root!()
    starts = serve!(root, true)

    assert [] = root |> pass([@ci], nil, true) |> serve_results()
    assert starts(starts) == 1
  end
end
