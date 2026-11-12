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
  """

  # Not async: each test boots `node` processes and probes real ports.
  use Factory.DataCase, async: false

  alias Factory.Projects.Project
  alias Factory.Queue.Worker
  alias Factory.SimulatedUsers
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
    require("http")
      .createServer((_request, response) => response.end("<h1>Done</h1>"))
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
    // A stand-in for Playwright: the page is the HTML the app really serves.
    let html = "";
    const locator = (name) => ({
      first: () => locator(name),
      or: () => locator(name),
      click: async () => {},
      fill: async () => {},
      focus: async () => {},
      count: async () => (html.includes(name) ? 1 : 0),
    });
    const page = {
      goto: async (url) => { html = await (await fetch(url)).text(); },
      getByRole: (_role, options) => locator(options.name),
      getByLabel: (name) => locator(name),
      getByText: (name) => locator(name),
      keyboard: { press: async () => {}, type: async () => {} },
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
end
