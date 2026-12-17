defmodule Factory.InterfaceGate.MechanicalPassTest do
  @moduledoc """
  The interface gate inside the verifier's mechanical pass
  (`Factory.Queue.Worker.MechanicalPass`): a screen task with a blocking finding fails
  mechanically with the rule and `file:line`, back to the builder; a task with no screen area
  never runs it; what was unavailable goes to the cycle's note.
  """

  # async: false: the gate's switch is global application env.
  use Factory.QueueWorkerCase, async: false

  alias Factory.InterfaceGate
  alias Factory.Projects.Milestone
  alias Factory.Projects.Phase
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

  # --- the interface corrective (FAB-705.6) ------------------------------------------------

  @quality %{"pages" => ["/"], "widths" => [375, 1280]}

  # A `serve` stage whose app appends a line to `starts.txt` each time it goes up.
  defp serve!(root, dir, port \\ nil) do
    starts = Path.join(dir, "starts.txt")
    port = port || free_port()

    write(
      root,
      "serve.js",
      "require('fs').appendFileSync(#{Jason.encode!(starts)}, 'up\\n');" <>
        "require('http').createServer((q, s) => s.end('ok')).listen(#{port}, '127.0.0.1');\n"
    )

    write(
      root,
      "_management/ci.json",
      Jason.encode!(%{
        "stages" => [%{"name" => "serve", "command" => "node serve.js", "port" => port}]
      })
    )

    starts
  end

  defp starts(path) do
    case File.read(path) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      {:error, _} -> 0
    end
  end

  # A task of `root` cited by a milestone row titled `title` (the corrective the interface gate
  # gives birth to is cited as `fix: interface gate`), with the roadmap's `quality`.
  defp cited_task!(root, areas, title, quality \\ @quality) do
    project = project_at!(root)
    task = task!(project, %{status: :in_testing, attempts: 0, title: "P1 fix: whatever"})
    Enum.each(areas, &area!(task, &1))

    roadmap = %{"phases" => [%{"id" => "P1", "interface" => true}]}
    roadmap = if quality, do: Map.put(roadmap, "quality", quality), else: roadmap
    write(root, "_management/conception/roadmap.json", Jason.encode!(roadmap))

    phase =
      Repo.insert!(
        Phase.changeset(%Phase{}, %{project_id: project.id, version: "P1", position: 1})
      )

    Repo.insert!(
      Milestone.changeset(%Milestone{}, %{
        phase_id: phase.id,
        title: title,
        task_code: task.code,
        position: 1,
        corrective: true
      })
    )

    loaded(task)
  end

  defp interface_on!, do: configure!(enabled: true, detector: false)

  defp page_finding(rule, detail),
    do: %{rule: rule, severity: "error", file: "page", line: 0, detail: detail}

  defp listed({:retried, _note, results, _opts}), do: results
  defp listed(results) when is_list(results), do: results

  defp page_results(results),
    do: results |> listed() |> Enum.filter(&(&1.command == "interface gate: rendered page"))

  test "the interface corrective without a serve stage: a note, nothing failed" do
    root = git_root!()
    interface_on!()
    task = cited_task!(root, ["lib/p1.ex"], "fix: interface gate")
    page = fn _pages, _root, _opts -> {:ok, [page_finding("overlap", "covers")], []} end

    assert {:retried, note, results, _opts} =
             MechanicalPass.mechanical_pass(task, :verifier, interface_page: page)

    assert note =~ "Interface gate"
    assert note =~ "serve"
    assert page_results(results) == []
    refute Enum.any?(results, &(&1.state == :failed))
  end

  test "the interface corrective on a busy port: a note, nothing failed", %{dir: dir} do
    root = git_root!()
    interface_on!()
    {:ok, busy} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
    {:ok, port} = :inet.port(busy)
    on_exit(fn -> :gen_tcp.close(busy) end)
    starts = serve!(root, dir, port)
    task = cited_task!(root, ["lib/p1.ex"], "fix: interface gate")
    page = fn _pages, _root, _opts -> {:ok, [page_finding("overlap", "covers")], []} end

    assert {:retried, note, results, _opts} =
             MechanicalPass.mechanical_pass(task, :verifier, interface_page: page)

    assert note =~ "port #{port}"
    assert page_results(results) == []
    assert starts(starts) == 0
  end

  test "the interface corrective of a roadmap with no quality: a note, the app never goes up",
       %{dir: dir} do
    root = git_root!()
    interface_on!()
    starts = serve!(root, dir)
    task = cited_task!(root, ["lib/p1.ex"], "fix: interface gate", nil)

    assert {:retried, note, results, _opts} = MechanicalPass.mechanical_pass(task, :verifier, [])
    assert note =~ "quality"
    assert page_results(results) == []
    assert starts(starts) == 0
  end

  test "a screen task that is not the interface corrective never puts the app up", %{dir: dir} do
    root = git_root!()
    write(root, "src/index.html", "<!doctype html><title>x</title>")
    starts = serve!(root, dir)
    {detector, _ran} = detector!(dir, [script_error()])
    configure!(enabled: true, detector: detector)
    test = self()
    page = fn pages, _root, _opts -> send(test, {:page, pages}) && {:ok, [], []} end

    # Cited by a milestone row of another kind: read by the structure, not by the title.
    task = cited_task!(root, ["src/index.html"], "fix: visual review")
    results = MechanicalPass.mechanical_pass(task, :verifier, interface_page: page)

    assert starts(starts) == 0, "a screen task that is not the corrective put the app up"
    refute_received {:page, _}
    assert is_list(results)
    assert page_results(results) == []
    assert [%{state: :failed}] = gate_results(results)
  end

  test "a rule ignored with a reason does not block the interface corrective", %{dir: dir} do
    root = git_root!()
    interface_on!()
    starts = serve!(root, dir)

    write(
      root,
      "_management/interface-gate.json",
      Jason.encode!(%{"ignore" => [%{"rule" => "overlap", "reason" => "a sticky bar"}]})
    )

    task = cited_task!(root, ["lib/p1.ex"], "fix: interface gate")
    page = fn _pages, _root, _opts -> {:ok, [page_finding("overlap", "the bar covers")], []} end

    results =
      MechanicalPass.mechanical_pass(task, :verifier,
        interface_page: page,
        probe_ms: 50,
        stop_wait_ms: 500
      )

    assert [%{state: :passed, implicit: true}] = page_results(results)
    assert starts(starts) == 1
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

  # FAB-404.13: the colour rule gives a gate to the surfaces the detector cannot read.
  describe "the colour literal outside the theme files" do
    @rule "colour-literal-outside-theme"

    defp go_screen!(root, opts \\ []) do
      write(root, "internal/ui/list.go", "package ui\n\nvar title = \"#0E4A47\"\n")

      write(
        root,
        "_management/conception/roadmap.json",
        Jason.encode!(%{"surface" => "terminal", "phases" => [%{"id" => "P1"}]})
      )

      if Keyword.get(opts, :design, true),
        do: write(root, "_management/DESIGN.md", "# Design\n\nBrand: #0E4A47\n")

      screen_task!(root, ["internal/ui/list.go"])
    end

    test "a Go screen task, the detector off: one implicit criterion passed listing the warning" do
      root = git_root!()
      configure!(enabled: true, detector: false)

      results = MechanicalPass.mechanical_pass(go_screen!(root), :verifier, [])

      assert [%{state: :passed, implicit: true, output: output}] = gate_results(results)
      assert output =~ "warning #{@rule} — internal/ui/list.go:3 — #0E4A47"
    end

    test "with the rule in blocking: failed, class delivery" do
      root = git_root!()
      configure!(enabled: true, detector: false, blocking: [@rule])

      results = MechanicalPass.mechanical_pass(go_screen!(root), :verifier, [])

      assert [%{state: :failed, class: :delivery, output: output}] = gate_results(results)
      assert output =~ "BLOCKS #{@rule} — internal/ui/list.go:3"
    end

    test "a project with no DESIGN.md: the gate is what it was (nothing, the detector off)" do
      root = git_root!()
      configure!(enabled: true, detector: false, blocking: [@rule])

      task = go_screen!(root, design: false)

      assert MechanicalPass.mechanical_pass(task, :verifier, []) == []
    end

    test "an exception for the rule and the file: no finding" do
      root = git_root!()
      configure!(enabled: true, detector: false, blocking: [@rule])

      write(
        root,
        "_management/interface-gate.json",
        Jason.encode!(%{
          "ignore" => [
            %{"rule" => @rule, "file" => "internal/ui/list.go", "reason" => "the logo's colours"}
          ]
        })
      )

      results = MechanicalPass.mechanical_pass(go_screen!(root), :verifier, [])

      assert [%{state: :passed, output: "no finding"}] = gate_results(results)
    end

    # FAB-707.37 (R-U3b): the detector only receives the files it reads (screens on the web).
    test "terminal, no DESIGN.md, a Go screen: the detector is not called, nothing ran",
         %{dir: dir} do
      root = git_root!()
      {detector, ran} = detector!(dir, [script_error()])
      configure!(enabled: true, detector: detector)

      assert InterfaceGate.verify(go_screen!(root, design: false)) == {[], nil}
      refute File.exists?(ran)
    end

    test "terminal, a Go screen and a stylesheet: the detector receives only the stylesheet",
         %{dir: dir} do
      root = git_root!()
      write(root, "web/app.css", "body { margin: 0 }\n")
      go_screen!(root, design: false)
      {detector, ran} = detector!(dir, [])
      configure!(enabled: true, detector: detector)
      task = screen_task!(root, ["internal/ui/list.go", "web/app.css"])

      assert {[%{state: :passed}], nil} = InterfaceGate.verify(task)
      args = File.read!(ran)
      assert args =~ "web/app.css"
      refute args =~ "list.go"
    end

    test "an exception for the rule in ANOTHER file leaves this one's finding" do
      root = git_root!()
      configure!(enabled: true, detector: false)

      write(
        root,
        "_management/interface-gate.json",
        Jason.encode!(%{
          "ignore" => [%{"rule" => @rule, "file" => "internal/ui/logo.go", "reason" => "logo"}]
        })
      )

      results = MechanicalPass.mechanical_pass(go_screen!(root), :verifier, [])

      assert [%{state: :passed, output: output}] = gate_results(results)
      assert output =~ "internal/ui/list.go:3"
    end
  end
end
