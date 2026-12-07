defmodule Factory.Queue.AppCriteriaTest do
  @moduledoc """
  FAB-705.3 (R-E3e): the verifier of a TASK starts the app for the criteria marked `needs_app`
  (the correctives of the simulated users, of the quality gates and of a milestone command run
  with the app up), with the URL in `FACTORY_APP_URL`, inside ONE
  `Factory.Milestone.Server.with_server/3`; the unmarked criteria run as before, without it.

  Real processes: the app is a `node` HTTP server, the criterion is the real
  `node _management/simulated_users/driver.mjs replay T1`, and Playwright is a stand-in package
  in the project's `node_modules` whose page is the HTML the app really serves. Without the app
  up the driver exits 2 with "app not reachable" (`playwright_test.exs` proves that side).

  FAB-705.8 (`i.`): the milestone replays the same usage script with the same app up.
  """

  # Not async: each test boots `node` processes and probes real ports.
  use Factory.DataCase, async: false

  alias Factory.Conception
  alias Factory.Conception.Phases
  alias Factory.Projects.Phase
  alias Factory.Projects.Project
  alias Factory.Provider.Fake
  alias Factory.Queue.Worker
  alias Factory.SimulatedUsers
  alias Factory.Tasks.Area
  alias Factory.Tasks.Criterion
  alias Factory.Tasks.Cycle
  alias Factory.Tasks.Task, as: TaskSchema
  alias Factory.Tools.Command
  alias Factory.Tools.ProcessTree

  @moduletag :capture_log

  @driver Path.expand("../../../priv/simulated_users/driver.mjs", __DIR__)

  # Every criterion here has a command: the verifier must decide with no model session at all.
  defmodule NoModel do
    @moduledoc false
    @behaviour Factory.Provider

    @impl Factory.Provider
    def chat(_request, _opts), do: {:error, :no_model_in_this_test}
  end

  setup do
    before = Application.get_env(:factory, :provider)
    Application.put_env(:factory, :provider, NoModel)

    root = Path.join(System.tmp_dir!(), "app-criteria-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    {:ok, _} = Command.run(root, "git", ["init"])

    on_exit(fn ->
      kill_app(root)
      File.rm_rf(root)

      if before,
        do: Application.put_env(:factory, :provider, before),
        else: Application.delete_env(:factory, :provider)
    end)

    write_project(root)
    {:ok, root: root, port: free_port()}
  end

  # --- the project ---------------------------------------------------------------------------

  defp write_project(root) do
    write(root, "app.js", """
    const fs = require("fs");
    fs.writeFileSync("app.pid", String(process.pid));
    fs.appendFileSync("starts.log", "x");
    require("http")
      .createServer((request, response) =>
        response.end(request.url === "/done" ? "<h1>Done</h1>" : "<h1>Start</h1>"),
      )
      .listen(Number(process.env.PORT), "127.0.0.1");
    """)

    # Exits 0 only when the app is NOT up: an unmarked criterion runs without the server.
    write(root, "down.js", """
    const port = JSON.parse(require("fs").readFileSync("_management/ci.json", "utf8"))
      .stages.find((s) => s.name === "serve").port;
    fetch("http://127.0.0.1:" + port, { signal: AbortSignal.timeout(2000) })
      .then(() => { console.error("the app is up"); process.exit(1); })
      .catch(() => process.exit(0));
    """)

    # Exits 0 only when FACTORY_APP_URL is the declared app's URL.
    write(root, "url.js", """
    const port = JSON.parse(require("fs").readFileSync("_management/ci.json", "utf8"))
      .stages.find((s) => s.name === "serve").port;
    const url = process.env.FACTORY_APP_URL;
    if (url !== "http://127.0.0.1:" + port) { console.error("FACTORY_APP_URL=" + url); process.exit(1); }
    """)

    # Exits 0 only when the app ANSWERS (a gate stage's command), 1 when it does not.
    write(root, "up.js", """
    const port = JSON.parse(require("fs").readFileSync("_management/ci.json", "utf8"))
      .stages.find((s) => s.name === "serve").port;
    fetch("http://127.0.0.1:" + port, { signal: AbortSignal.timeout(2000) })
      .then(() => process.exit(0))
      .catch(() => { console.error("the app is down"); process.exit(1); });
    """)

    write(root, "red.js", ~s|console.error("red command"); process.exit(1);|)

    # Red until `fixed.txt` exists, and red whenever the app is up: a roadmap command a project
    # test can be, which wants the port free.
    write(root, "flaky.js", """
    const fs = require("fs");
    const port = JSON.parse(fs.readFileSync("_management/ci.json", "utf8"))
      .stages.find((s) => s.name === "serve").port;
    if (!fs.existsSync("fixed.txt")) { console.error("not fixed yet"); process.exit(1); }
    fetch("http://127.0.0.1:" + port, { signal: AbortSignal.timeout(2000) })
      .then(() => { console.error("the app is up"); process.exit(1); })
      .catch(() => process.exit(0));
    """)

    write(root, "touch.js", ~s|require("fs").writeFileSync("touched.txt", "x");|)

    write(root, "_management/simulated_users/driver.mjs", File.read!(@driver))

    write(
      root,
      "_management/simulated_users/tasks.json",
      Jason.encode!([
        %{
          "id" => "T1",
          "goal" => "reach the done screen",
          "start_path" => "/",
          "reference" => [%{"kind" => "click", "role" => "button", "name" => "Go"}],
          "success" => %{"role" => "heading", "name" => "Done"}
        }
      ])
    )

    write(
      root,
      "node_modules/playwright/package.json",
      ~s({"name": "playwright", "main": "index.js"})
    )

    write(root, "node_modules/playwright/index.js", """
    // A stand-in for Playwright: the page is the HTML the app really serves, and a click goes to
    // /done, so the success shows only after the step.
    let html = "";
    let base = "";
    const locator = (name) => ({
      first: () => locator(name),
      or: () => locator(name),
      click: async () => { html = await (await fetch(new URL("/done", base))).text(); },
      fill: async () => {},
      focus: async () => {},
      count: async () => (html.includes(name) ? 1 : 0),
      waitFor: async () => { if (!html.includes(name)) throw new Error("timeout"); },
    });
    const page = {
      goto: async (url) => { base = url; html = await (await fetch(url)).text(); },
      getByRole: (_role, options) => locator(options.name),
      getByLabel: (name) => locator(name),
      getByText: (name) => locator(name),
      keyboard: { press: async () => {}, type: async () => {} },
      on: () => {},
    };
    exports.chromium = {
      launch: async () => ({ newPage: async () => page, close: async () => {} }),
    };
    """)
  end

  defp serve!(root, port) do
    write(
      root,
      "_management/ci.json",
      Jason.encode!(%{
        "stages" => [
          %{
            "name" => "serve",
            "command" => "node app.js",
            "port" => port,
            "ready_timeout_ms" => 30_000
          }
        ]
      })
    )
  end

  defp serve_and_gate!(root, port, gate_command) do
    stages =
      [%{"name" => "gate:contrast", "command" => gate_command}] ++
        if port,
          do: [
            %{
              "name" => "serve",
              "command" => "node app.js",
              "port" => port,
              "ready_timeout_ms" => 30_000
            }
          ],
          else: []

    write(root, "_management/ci.json", Jason.encode!(%{"stages" => stages}))
  end

  defp starts(root) do
    case File.read(Path.join(root, "starts.log")) do
      {:ok, text} -> byte_size(text)
      _ -> 0
    end
  end

  defp write(root, path, content) do
    absolute = Path.join(root, path)
    File.mkdir_p!(Path.dirname(absolute))
    File.write!(absolute, content)
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  defp answers?(port) do
    case :gen_tcp.connect({127, 0, 0, 1}, port, [], 500) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _reason} ->
        false
    end
  end

  # Only if a test failed before the teardown: the server kills its own tree.
  defp kill_app(root) do
    with {:ok, text} <- File.read(Path.join(root, "app.pid")),
         {pid, _} <- Integer.parse(String.trim(text)) do
      ProcessTree.kill(pid)
    end
  end

  defp task!(root, criteria) do
    project =
      %Project{}
      |> Project.changeset(%{
        name: "app-criteria-#{System.unique_integer([:positive])}",
        path: root
      })
      |> Repo.insert!()

    task =
      %TaskSchema{}
      |> TaskSchema.changeset(%{
        project_id: project.id,
        code: "T-#{100 + System.unique_integer([:positive])}",
        title: "a corrective",
        status: :in_testing,
        attempts: 0
      })
      |> Repo.insert!()

    for {text, command, needs_app} <- criteria do
      %Criterion{}
      |> Criterion.changeset(%{
        task_id: task.id,
        text: text,
        command: command,
        level: :executed,
        needs_app: needs_app
      })
      |> Repo.insert!()
    end

    task
  end

  defp cycle!(task), do: Repo.one!(from(c in Cycle, where: c.task_id == ^task.id))

  # --- the proof -----------------------------------------------------------------------------

  test "a corrective that replays the reference path is approved with the app up; the rest runs without it",
       %{root: root, port: port} do
    serve!(root, port)

    task =
      task!(root, [
        {"the reference path of T1 reaches its success", SimulatedUsers.replay_command("T1"),
         true},
        {"the app's URL reaches the criterion", "node url.js", true},
        {"an unmarked criterion runs without the app", "node down.js", false}
      ])

    assert :ok = Worker.execute(task.id, :verifier)

    cycle = cycle!(task)
    assert cycle.outcome == "approved", cycle.report
    assert Repo.get!(TaskSchema, task.id).status == :in_review
    assert cycle.report =~ "replay T1` → **PASSED**"
    assert cycle.report =~ "node url.js` → **PASSED**"
    assert cycle.report =~ "node down.js` → **PASSED**"

    # The server went down with the criteria.
    refute answers?(port)
  end

  test "a criterion that needs the app in a project with no serve stage fails, saying why, and never runs",
       %{root: root} do
    task = task!(root, [{"the app does something", "node touch.js", true}])

    assert :ok = Worker.execute(task.id, :verifier)

    cycle = cycle!(task)
    assert cycle.outcome == "criterion_failed", cycle.report
    assert Repo.get!(TaskSchema, task.id).status == :in_progress
    assert cycle.report =~ "node touch.js` → **FAILED**"
    assert cycle.report =~ "needs the app up"
    assert cycle.report =~ "no serve stage"
    refute File.exists?(Path.join(root, "touched.txt"))
  end

  # R-Z46: the criterion of a PLANNED task (needs_app false) that runs a `gate:*` stage's command
  # runs with the app up when the tree declares `serve`.
  test "a. a planned criterion that runs a gate stage's command runs with the app up",
       %{root: root, port: port} do
    serve_and_gate!(root, port, "node url.js")
    task = task!(root, [{"the contrast gate", "node url.js", false}])

    assert :ok = Worker.execute(task.id, :verifier)

    cycle = cycle!(task)
    assert cycle.outcome == "approved", cycle.report
    assert cycle.report =~ "node url.js` → **PASSED**"
    assert starts(root) == 1
    refute answers?(port)
  end

  test "b. without a serve stage the same criterion runs as before, with no app-less failure",
       %{root: root} do
    serve_and_gate!(root, nil, "node touch.js")
    task = task!(root, [{"the contrast gate", "node touch.js", false}])

    assert :ok = Worker.execute(task.id, :verifier)

    cycle = cycle!(task)
    assert cycle.outcome == "approved", cycle.report
    refute cycle.report =~ "no serve stage"
    assert File.exists?(Path.join(root, "touched.txt"))
  end

  test "c. a command that is no gate stage's does not start the app", %{root: root, port: port} do
    serve_and_gate!(root, port, "node url.js")
    task = task!(root, [{"unrelated", "node down.js", false}])

    assert :ok = Worker.execute(task.id, :verifier)

    assert cycle!(task).outcome == "approved"
    assert starts(root) == 0
  end

  test "d. a task with ci.json in its areas starts the app once", %{root: root, port: port} do
    serve_and_gate!(root, port, "node url.js")
    task = task!(root, [{"the contrast gate", "node url.js", false}])
    Repo.insert!(Area.changeset(%Area{}, %{task_id: task.id, path: "_management/ci.json"}))

    assert :ok = Worker.execute(task.id, :verifier)

    assert cycle!(task).outcome == "approved"
    assert starts(root) == 1
  end

  # FAB-705.9 (h): the terminal driver's replay, marked as the plan marks it, passes the
  # mechanical pass with no app: the real `uv`, the real driver, the console fixture of R-U23.
  @tag timeout: 300_000
  if is_nil(System.find_executable("uv")) or not match?({:win32, _}, :os.type()),
    do: @tag(skip: "needs uv on Windows: the driver drives a Windows pseudoconsole")

  test "h. a terminal replay runs in the verifier without the app and is approved",
       %{root: root} do
    SimulatedUsers.install_driver(%Project{path: root}, :terminal)
    fixture = Path.expand("../../support/fixtures/simulated_users/console_app.py", __DIR__)

    write(
      root,
      "_management/simulated_users/tasks.json",
      Jason.encode!([
        %{
          "id" => "P1-U1",
          "goal" => "type a key",
          "command" => ["python", fixture, "keys"],
          "success" => %{"text" => "keys: x"},
          "reference" => [%{"kind" => "type", "value" => "x"}]
        }
      ])
    )

    command = SimulatedUsers.replay_command("P1-U1", :terminal)

    task =
      task!(root, [{"P1-U1 reaches its text", command, SimulatedUsers.replay_needs_app?(command)}])

    assert :ok = Worker.execute(task.id, :verifier)

    cycle = cycle!(task)
    assert cycle.outcome == "approved", cycle.report
    assert cycle.report =~ "terminal.py replay P1-U1` → **PASSED**"
  end

  test "an app that does not start fails the marked criteria with the app's own output",
       %{root: root, port: port} do
    write(root, "app.js", ~s|console.log("boom at boot"); process.exit(3);|)
    serve!(root, port)
    task = task!(root, [{"the app does something", "node touch.js", true}])

    assert :ok = Worker.execute(task.id, :verifier)

    cycle = cycle!(task)
    assert cycle.outcome == "criterion_failed", cycle.report
    assert cycle.report =~ "boom at boot"
    refute File.exists?(Path.join(root, "touched.txt"))
  end

  # --- the milestone (FAB-705.8) -------------------------------------------------------------

  # A one-phase roadmap planned with the fake provider, its tasks done: the milestone is next.
  defp milestone!(root, command \\ "node ok.js") do
    Application.put_env(:factory, :provider, Fake)
    write(root, "ok.js", "")

    project =
      %Project{}
      |> Project.changeset(%{
        name: "app-milestone-#{System.unique_integer([:positive])}",
        path: root,
        conception_state: "awaiting_approval"
      })
      |> Repo.insert!()

    p1 = %{
      "id" => "P1",
      "title" => "phase P1",
      "objective" => "the done screen",
      "deliverables" => ["done"],
      "milestone" => %{"criterion" => "P1 works", "command" => command},
      "planned_tasks" => Enum.map(1..8, &"task #{&1}"),
      "depends_on" => []
    }

    write(root, "_management/conception/roadmap.json", Jason.encode!(%{"phases" => [p1]}))
    {:ok, approved} = Conception.approve(project)

    tasks =
      for id <- 1..8 do
        %{
          "id" => id,
          "title" => "P1 task #{id}",
          "goal" => "part #{id}",
          "context" => "c",
          "areas" => ["lib/p1_#{id}.js"],
          "criteria" => [%{"text" => "ok", "command" => "node ok.js"}],
          "dependencies" => [],
          "reads" => []
        }
      end

    plan = %{
      "tasks" => tasks,
      "phases" => [
        %{"version" => "P1", "title" => "P1", "milestones" => [%{"title" => "m", "task" => 1}]}
      ]
    }

    answer = Fake.response(blocks: [%{type: :text, text: "```json
#{Jason.encode!(plan)}
```"}])
    {:ok, needle} = Fake.start(script: [answer])
    {:ok, _} = Phases.plan_phase(approved, "P1", needle: needle)

    from(t in TaskSchema, where: t.project_id == ^approved.id)
    |> Repo.update_all(set: [status: :done])

    {approved, Repo.get_by!(Phase, project_id: approved.id, version: "P1")}
  end

  defp close!(project, phase) do
    {:ok, needle} = Fake.start(script: [])
    Phases.close_phase(project, phase, needle: needle, delivery: fn _root -> :ok end)
  end

  test "i. a milestone whose usage script reaches its success passes", %{root: root, port: port} do
    serve!(root, port)
    {project, phase} = milestone!(root)

    assert {:ok, _closed} = close!(project, phase)
    assert Phases.state(project)["phases"]["P1"]["status"] == "done"
    refute answers?(port)
  end

  test "i. a milestone whose success never shows fails, with the replay as the corrective",
       %{root: root, port: port} do
    write(
      root,
      "app.js",
      File.read!(Path.join(root, "app.js")) |> String.replace("Done", "Other")
    )

    serve!(root, port)
    {project, phase} = milestone!(root)

    assert {:ok, :milestone_failed} = close!(project, phase)

    [fix] =
      Repo.all(
        from(t in TaskSchema,
          where: t.project_id == ^project.id and like(t.title, "P1 fix%"),
          preload: :criteria
        )
      )

    assert [%{command: "node _management/simulated_users/driver.mjs replay T1", needs_app: true}] =
             fix.criteria

    assert Phases.state(project)["phases"]["P1"]["last_milestone_failure"]["output_tail"] =~
             "ends without"
  end

  # --- R-Z50: the roadmap command runs with the app down ------------------------------------

  defp fixes!(project) do
    Repo.all(
      from(t in TaskSchema,
        where: t.project_id == ^project.id and like(t.title, "P1 fix%"),
        preload: :criteria
      )
    )
  end

  test "R-Z50 a. a roadmap command that wants the port free passes the milestone",
       %{root: root, port: port} do
    serve!(root, port)
    {project, phase} = milestone!(root, "node down.js")

    assert {:ok, _closed} = close!(project, phase)
    assert Phases.state(project)["phases"]["P1"]["status"] == "done"
    assert starts(root) == 1, "the app starts after the command, for the usage script"
    refute answers?(port)
  end

  test "R-Z50 b. a command that runs a gate stage keeps the app up",
       %{root: root, port: port} do
    serve_and_gate!(root, port, "node up.js")
    {project, phase} = milestone!(root, "node up.js")

    assert {:ok, _closed} = close!(project, phase)
    assert Phases.state(project)["phases"]["P1"]["status"] == "done"
    refute answers?(port)
  end

  test "R-Z50 c d e. a red command stops the milestone before the app; its corrective runs without it",
       %{root: root, port: port} do
    serve!(root, port)
    {project, phase} = milestone!(root, "node flaky.js")

    assert {:ok, :milestone_failed} = close!(project, phase)
    assert starts(root) == 0, "the app must not start behind a red command"

    failure = Phases.state(project)["phases"]["P1"]["last_milestone_failure"]
    assert failure["command"] == "node flaky.js"
    assert failure["output_tail"] =~ "not fixed yet"
    assert [%{"command" => "node flaky.js"} = only] = failure["failures"]
    refute Map.has_key?(only, "gate")

    assert [fix] = fixes!(project)

    assert [
             %{command: "node flaky.js", level: :executed, needs_app: false},
             %{command: "node _management/simulated_users/driver.mjs replay T1", needs_app: true}
           ] = fix.criteria

    write(root, "fixed.txt", "x")
    Repo.update_all(from(t in TaskSchema, where: t.id == ^fix.id), set: [status: :in_testing])

    assert :ok = Worker.execute(fix.id, :verifier)

    cycle = cycle!(fix)
    assert cycle.outcome == "approved", cycle.report
    assert cycle.report =~ "node flaky.js` → **PASSED**"
  end

  test "R-Z50 d. the corrective of a red gate command keeps needs_app", %{root: root, port: port} do
    serve_and_gate!(root, port, "node red.js")
    {project, phase} = milestone!(root, "node red.js")

    assert {:ok, :milestone_failed} = close!(project, phase)
    assert starts(root) == 1
    assert [fix] = fixes!(project)
    assert [%{command: "node red.js", needs_app: true} | _] = fix.criteria
  end
end
