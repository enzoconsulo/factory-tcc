defmodule Factory.InterfaceGate.MechanicalPassTest do
  @moduledoc """
  The interface gate inside the verifier's mechanical pass
  (`Factory.Queue.Worker.MechanicalPass`): a screen task with a blocking finding fails
  mechanically with the rule and `file:line`, back to the builder; a task with no screen area
  never runs it; what was unavailable goes to the cycle's note.
  """

  # async: false: the gate's switch is global application env.
  use Factory.QueueWorkerCase, async: false

  alias Factory.Queue.Worker.MechanicalPass
  alias Factory.Tasks.Task, as: TaskSchema

  setup do
    before = Application.get_env(:factory, :interface_gate)
    dir = Path.join(System.tmp_dir!(), "gate-pass-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    on_exit(fn ->
      File.rm_rf(dir)

      case before do
        nil -> Application.delete_env(:factory, :interface_gate)
        value -> Application.put_env(:factory, :interface_gate, value)
      end
    end)

    %{dir: dir}
  end

  defp configure!(changes) do
    config = Application.get_env(:factory, :interface_gate, [])
    Application.put_env(:factory, :interface_gate, Keyword.merge(config, changes))
  end

  # A detector that records its arguments and answers `findings` with exit 2.
  defp detector!(dir, findings) do
    out = Path.join(dir, "out.json")
    File.write!(out, Jason.encode!(findings))
    ran = Path.join(dir, "ran.txt")
    script = Path.join(dir, "fake-detector.js")

    File.write!(
      script,
      "const fs = require('fs');" <>
        "fs.appendFileSync(#{Jason.encode!(ran)}, process.argv.slice(2).join(' ') + '\\n');" <>
        "process.stdout.write(fs.readFileSync(#{Jason.encode!(out)})); process.exitCode = 2;\n"
    )

    {{"node", [script]}, ran}
  end

  defp loaded(task),
    do: TaskSchema |> Repo.get!(task.id) |> Repo.preload([:project, :areas, :criteria])

  defp screen_task!(root, areas) do
    task = task!(project_at!(root), %{status: :in_testing, attempts: 0})
    Enum.each(areas, &area!(task, &1))
    loaded(task)
  end

  defp gate_results(results), do: Enum.filter(results, &(&1.command == "interface gate"))

  defp script_error do
    %{
      "antipattern" => "script-error",
      "name" => "Uncaught script error on load",
      "severity" => "error",
      "category" => "quality",
      "file" => "src/index.html",
      "line" => 7,
      "snippet" => "ReferenceError: cart is not defined"
    }
  end

  test "a screen task with a blocking finding fails mechanically with the rule and file:line",
       %{dir: dir} do
    root = git_root!()
    write(root, "src/index.html", "<!doctype html><title>x</title>")
    write(root, "lib/server.ex", "")
    {detector, ran} = detector!(dir, [script_error()])
    configure!(enabled: true, detector: detector)

    task = screen_task!(root, ["src/index.html", "lib/server.ex"])
    results = MechanicalPass.mechanical_pass(task, :verifier, [])

    assert [%{state: :failed, implicit: true, class: :delivery} = gate] = gate_results(results)
    assert gate.output =~ "script-error"
    assert gate.output =~ "src/index.html:7"
    # Only the screen areas go to the detector.
    assert File.read!(ran) =~ "detect --json src/index.html"
    refute File.read!(ran) =~ "lib/server.ex"
  end

  # FAB-404.11: a finding of the whole page has no owner at the task level (the cart task cannot
  # fix an overlap on the home page), so the task runs only the detector; the rendered page is
  # the conception's and the milestone's.
  test "a project WITH a serve stage: the task's gate never starts the app", %{dir: dir} do
    root = git_root!()
    write(root, "src/index.html", "<!doctype html><title>x</title>")
    started = Path.join(dir, "started.txt")
    port = free_port()

    write(
      root,
      "serve.js",
      "require('fs').writeFileSync(#{Jason.encode!(started)}, 'up');" <>
        "require('http').createServer((q, s) => s.end('ok')).listen(#{port}, '127.0.0.1');\n"
    )

    write(
      root,
      "_management/ci.json",
      Jason.encode!(%{
        "stages" => [
          %{"name" => "tests", "command" => "mix test"},
          %{"name" => "serve", "command" => "node serve.js", "port" => port}
        ]
      })
    )

    {detector, ran} = detector!(dir, [script_error()])
    configure!(enabled: true, detector: detector)

    task = screen_task!(root, ["src/index.html"])
    results = MechanicalPass.mechanical_pass(task, :verifier, [])

    refute File.exists?(started), "the task's gate started the project's app"
    # The detector's answer, and nothing unavailable: no page was asked for.
    assert is_list(results)
    assert [%{state: :failed} = gate] = gate_results(results)
    assert gate.output =~ "script-error — src/index.html:7"
    assert File.read!(ran) =~ "detect --json src/index.html"
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  test "warnings only: the gate passes and lists them", %{dir: dir} do
    root = git_root!()
    write(root, "src/App.tsx", "export const App = () => null;")
    warning = %{script_error() | "antipattern" => "cream-palette", "severity" => "warning"}
    {detector, _ran} = detector!(dir, [warning])
    configure!(enabled: true, detector: detector)

    results = MechanicalPass.mechanical_pass(screen_task!(root, ["src/App.tsx"]), :verifier, [])

    assert [%{state: :passed, output: output}] = gate_results(results)
    assert output =~ "cream-palette"
  end

  test "a task with no screen area never runs the gate", %{dir: dir} do
    root = git_root!()
    write(root, "src/server/routes.ts", "export {}")
    {detector, ran} = detector!(dir, [script_error()])
    configure!(enabled: true, detector: detector)

    task = screen_task!(root, ["src/server/routes.ts"])

    assert MechanicalPass.mechanical_pass(task, :verifier, []) == []
    refute File.exists?(ran)
  end

  test "an unavailable detector goes to the cycle's note, not to a failure" do
    root = git_root!()
    write(root, "src/index.html", "<!doctype html><title>x</title>")
    configure!(enabled: true, detector: {"no-such-npx-#{System.unique_integer([:positive])}", []})

    task = screen_task!(root, ["src/index.html"])

    assert {:retried, note, results, _opts} = MechanicalPass.mechanical_pass(task, :verifier, [])
    assert note =~ "Interface gate"
    assert note =~ "unavailable"
    assert gate_results(results) == []
  end

  test "disabled, a screen task runs no gate", %{dir: dir} do
    root = git_root!()
    write(root, "src/index.html", "<!doctype html><title>x</title>")
    {detector, ran} = detector!(dir, [script_error()])
    configure!(enabled: false, detector: detector)

    task = screen_task!(root, ["src/index.html"])

    assert MechanicalPass.mechanical_pass(task, :verifier, []) == []
    refute File.exists?(ran)
  end
end
