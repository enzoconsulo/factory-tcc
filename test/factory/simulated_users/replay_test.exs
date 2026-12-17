defmodule Factory.SimulatedUsers.ReplayTest do
  @moduledoc """
  FAB-705.4 (R-E4d), FAB-705.9: the replay criterion of a usage task. `replay_id/1` reads the id
  back from its command (the page's or the terminal's driver), `required_in_plan?/2` says when a phase plan must carry the usage task, and
  `driver.mjs replay <id>` refuses an incomplete simulated task BEFORE looking for the app.

  `async: false`: the test changes the application env.
  """

  use ExUnit.Case, async: false

  alias Factory.SimulatedUsers
  alias Factory.SimulatedUsers.Browser.Playwright

  setup do
    previous = Application.get_env(:factory, :simulated_users)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:factory, :simulated_users, previous),
        else: Application.delete_env(:factory, :simulated_users)
    end)

    :ok
  end

  describe "replay_id/1" do
    test "is the inverse of replay_command/1" do
      assert SimulatedUsers.replay_id(SimulatedUsers.replay_command("P1-U1")) == {:ok, "P1-U1"}
    end

    test "another script or more than one id is not a replay" do
      assert SimulatedUsers.replay_id("node x.mjs replay P1-U1") == :error
      assert SimulatedUsers.replay_id(SimulatedUsers.replay_command("a b")) == :error
      assert SimulatedUsers.replay_id(SimulatedUsers.replay_command("")) == :error
      assert SimulatedUsers.replay_id("mix test test/x_test.exs") == :error
    end

    # FAB-705.9: the terminal driver's command is a replay too, and only the page's needs the app.
    test "reads both drivers back; only the page replay needs the app up" do
      page = SimulatedUsers.replay_command("P1-U1")
      terminal = SimulatedUsers.replay_command("P1-U1", :terminal)

      assert terminal == "uv run --script _management/simulated_users/terminal.py replay P1-U1"
      assert SimulatedUsers.replay_id(terminal) == {:ok, "P1-U1"}
      assert SimulatedUsers.replay_driver(page) == :page
      assert SimulatedUsers.replay_driver(terminal) == :terminal
      assert SimulatedUsers.replay_driver("uv run --script x.py replay P1-U1") == nil
      assert SimulatedUsers.replay_id(SimulatedUsers.replay_command("a b", :terminal)) == :error

      assert SimulatedUsers.replay_needs_app?(page)
      refute SimulatedUsers.replay_needs_app?(terminal)
      refute SimulatedUsers.replay_needs_app?("mix test")
    end

    # FAB-705.10: the real window replays one id or several in one call, never in a task.
    test "the real window: one or more ids, no app, and no single-id replay" do
      one = SimulatedUsers.replay_command("P1-U1", :window)
      three = SimulatedUsers.replay_command(~w(P1-U1 P1-U2 P1-U3), :window)

      assert one == "uv run --script _management/simulated_users/window.py replay P1-U1"

      assert three ==
               "uv run --script _management/simulated_users/window.py replay P1-U1 P1-U2 P1-U3"

      for command <- [one, three] do
        assert SimulatedUsers.replay_driver(command) == :window
        refute SimulatedUsers.replay_needs_app?(command)
        assert SimulatedUsers.replay_id(command) == :error
      end

      assert SimulatedUsers.replay_driver(SimulatedUsers.replay_command("", :window)) == nil
      assert SimulatedUsers.replay_driver(one <> "  P1-U2") == nil
    end
  end

  describe "window_hours_now/1 (FAB-705.10)" do
    @hours ["2026-11-28T09:00/2026-11-28T23:59", "2026-11-29T09:00/2026-11-29T23:59"]

    defp hours_at(hours, at) do
      Application.put_env(:factory, :simulated_users, %{window_hours: hours})
      SimulatedUsers.window_hours_now(NaiveDateTime.from_iso8601!(at))
    end

    test "inside a span with 5 minutes to spare: every span, joined as the driver reads them" do
      assert hours_at(@hours, "2026-11-28T20:00:00") == Enum.join(@hours, ",")
      assert hours_at(@hours, "2026-11-29T23:54:00") == Enum.join(@hours, ",")
    end

    test "outside, with an empty list, or 4 minutes to spare: nil" do
      assert hours_at(@hours, "2026-11-29T08:59:00") == nil
      assert hours_at(@hours, "2026-11-28T23:55:00") == nil
      assert hours_at([], "2026-11-28T20:00:00") == nil
      assert hours_at(["not hours"], "2026-11-28T20:00:00") == nil
    end

    test "the default and the test config never run it" do
      Application.delete_env(:factory, :simulated_users)
      assert SimulatedUsers.config().window_hours == []
      assert SimulatedUsers.window_hours_now() == nil
    end
  end

  describe "required_in_plan?/2" do
    @url %{"quality" => %{"flows" => ["sign up"]}}
    @terminal %{"surface" => "terminal", "quality" => %{"screens" => "stage"}}
    @screen %{"id" => "P1", "interface" => true}

    test "the default: the script on, the personas off (FAB-705.8)" do
      Application.delete_env(:factory, :simulated_users)
      assert %{script: true, enabled: false} = SimulatedUsers.config()
      assert SimulatedUsers.required_in_plan?(@url, @screen)
    end

    test "the script alone: a phase with a page needs the usage task" do
      Application.put_env(:factory, :simulated_users, %{enabled: false, script: true})
      assert SimulatedUsers.required_in_plan?(@url, @screen)
    end

    test "a phase without interface does not need it" do
      Application.put_env(:factory, :simulated_users, %{enabled: true, script: true})
      refute SimulatedUsers.required_in_plan?(@url, %{"id" => "P1"})
      refute SimulatedUsers.required_in_plan?(@url, %{"id" => "P1", "interface" => false})
    end

    test "a terminal needs it with the factory on Windows, where its driver runs (FAB-705.9)" do
      Application.put_env(:factory, :simulated_users, %{enabled: false, script: true})
      assert SimulatedUsers.required_in_plan?(@terminal, @screen, {:win32, :nt})
      assert SimulatedUsers.required_in_plan?(%{"surface" => "terminal"}, @screen, {:win32, :nt})
      refute SimulatedUsers.required_in_plan?(@terminal, @screen, {:unix, :linux})
      refute SimulatedUsers.required_in_plan?(@terminal, %{"id" => "P1"}, {:win32, :nt})
    end

    test "a stage screen of a phone or a desktop window does not need it: no driver" do
      Application.put_env(:factory, :simulated_users, %{enabled: true, script: true})

      for surface <- ["mobile", "desktop"] do
        stage = %{"surface" => surface, "quality" => %{"screens" => "stage"}}
        refute SimulatedUsers.required_in_plan?(stage, @screen, {:win32, :nt})
        assert SimulatedUsers.required_in_plan?(%{"surface" => surface}, @screen, {:win32, :nt})
      end
    end

    test "both keys off: no usage task" do
      Application.put_env(:factory, :simulated_users, %{enabled: false, script: false})
      refute SimulatedUsers.required_in_plan?(@url, @screen)
    end

    test "the personas alone still need it" do
      Application.put_env(:factory, :simulated_users, %{enabled: true, script: false})
      assert SimulatedUsers.required_in_plan?(@url, @screen)
    end
  end

  describe "driver.mjs replay" do
    setup do
      root = Path.join(System.tmp_dir!(), "replay-#{System.unique_integer([:positive])}")
      File.mkdir_p!(Path.join([root, "_management", "simulated_users"]))
      on_exit(fn -> File.rm_rf(root) end)
      %{root: root}
    end

    defp replay(root, entry) do
      File.write!(
        Path.join([root, "_management", "simulated_users", "tasks.json"]),
        Jason.encode!([entry])
      )

      driver = Application.app_dir(:factory, "priv/simulated_users/driver.mjs")

      System.cmd("node", [driver, "replay", "P1-U1"],
        cd: root,
        stderr_to_stdout: true,
        env: [{"FACTORY_APP_URL", nil}]
      )
    end

    defp complete do
      %{
        "id" => "P1-U1",
        "goal" => "add a card",
        "start_path" => "/",
        "success" => %{"role" => "heading", "name" => "Card added"},
        "reference" => [%{"kind" => "click", "role" => "button", "name" => "Add"}]
      }
    end

    test "an entry without goal exits 1 before looking for the app", %{root: root} do
      {output, code} = replay(root, Map.delete(complete(), "goal"))

      assert code == 1
      assert output =~ "incomplete"
      assert output =~ "goal"
    end

    test "every missing field is named", %{root: root} do
      entry = complete() |> Map.delete("start_path") |> Map.put("reference", [])
      {output, 1} = replay(root, Map.put(entry, "success", %{"role" => "heading"}))

      assert output =~ "needs start_path, success.name, reference"
    end

    test "a complete entry and no app exits 2, as before", %{root: root} do
      {output, code} = replay(root, complete())

      assert code == 2
      assert output =~ "app not reachable"
    end

    # FAB-705.8: reload, a reloading key refused, and a native dialog answered by the step.
    test "reload reloads the page and the replay goes on", %{root: root} do
      entry = with_reference([%{"kind" => "reload"}])
      {output, code, calls} = replay_up(root, entry, %{"done_after" => "reload 20000"})

      assert code == 0, output
      assert "reload 20000" in calls
    end

    test "press F5 is refused; press Enter goes on as before", %{root: root} do
      f5 = with_reference([%{"kind" => "press", "value" => "F5"}])
      {output, code, calls} = replay_up(root, f5, %{"done_after" => "goto"})

      assert code == 1
      assert output =~ ~s(press F5 does not reload a page in this driver: use {"kind": "reload"})
      refute "press F5" in calls

      enter = with_reference([%{"kind" => "press", "value" => "Enter"}])
      {output, code, _calls} = replay_up(root, enter, %{"done_after" => "press Enter"})
      assert code == 0, output
    end

    test "control+r is refused too, whatever the case", %{root: root} do
      entry = with_reference([%{"kind" => "press", "value" => "control+r"}])
      {output, 1, _calls} = replay_up(root, entry, %{"done_after" => "goto"})

      assert output =~ ~s(use {"kind": "reload"})
    end

    test "dialog accept answers the dialog the step opens", %{root: root} do
      entry = with_reference([click("Remove", %{"dialog" => "accept"})])
      page = %{"dialog" => "Remove the card?", "done_after" => "accept"}
      {output, code, calls} = replay_up(root, entry, page)

      assert code == 0, output
      assert "accept" in calls
      refute "dismiss" in calls
    end

    test "dialog accept and no dialog opens: the step fails", %{root: root} do
      entry = with_reference([click("Add", %{"dialog" => "accept"})])
      {output, code, _calls} = replay_up(root, entry, %{"done_after" => "click Add"})

      assert code == 1
      assert output =~ "no dialog opened"
    end

    test "a dialog the step does not answer is dismissed and fails the step", %{root: root} do
      entry = with_reference([click("Remove", %{})])
      page = %{"dialog" => "Remove the card?", "done_after" => "click Remove"}
      {output, code, calls} = replay_up(root, entry, page)

      assert code == 1
      assert output =~ "a dialog opened (Remove the card?) and the step does not say the answer"
      assert output =~ ~s(add "dialog": "accept" or "dismiss")
      assert "dismiss" in calls
      refute "accept" in calls
    end

    test "any other dialog answer is an incomplete entry, before the app", %{root: root} do
      {output, code} = replay(root, with_reference([click("Remove", %{"dialog" => "maybe"})]))

      assert code == 1
      assert output =~ "incomplete"
      assert output =~ "dialog"
    end

    # FAB-705.8 (R-U44): the path's end waits for the success as each step waits for its target.
    test "a. the success shows up only after the last step: it is waited for", %{root: root} do
      page = %{"done_after" => "click Add", "delay_ms" => 300}
      {output, code, calls} = replay_up(root, complete(), page)

      assert code == 0, output
      assert output =~ "the reference path reaches"
      assert "waitFor attached 10000" in calls
    end

    test "b. the success never shows up: it waits up to STEP_MS and exits 1", %{root: root} do
      {output, code, calls} = replay_up(root, complete(), %{"done_after" => "never"})

      assert code == 1
      assert output =~ "the reference path ends without"
      assert "waitFor attached 10000" in calls
    end

    test "c. a step without a name that fails says only its kind", %{root: root} do
      entry = with_reference([%{"kind" => "reload"}])
      {output, code, _calls} = replay_up(root, entry, %{"refuse_reload" => true})

      assert code == 1
      assert output =~ "step 1 (reload) failed: reload refused"
      refute output =~ "undefined"
    end

    test "d. a step with a name that fails says it as before", %{root: root} do
      entry = with_reference([click("Add", %{"dialog" => "accept"})])
      {output, 1, _calls} = replay_up(root, entry, %{"done_after" => "click Add"})

      assert output =~ ~s{step 1 (click "Add") failed: no dialog opened}
    end

    # FAB-705.8: a live region's success is its TEXT (a status has no name from its content).
    # The stand-in page models roles and names only as given: that `<output>` is a status is
    # Playwright's, not proved here (no real browser in this suite).
    defp live(text), do: Map.put(complete(), "success", %{"role" => "status", "name" => text})

    defp page(role, text, after_call \\ "click Add") do
      %{
        "done_after" => after_call,
        "dom" => [
          %{"role" => "button", "name" => "Add"},
          %{"role" => role, "text" => text, "after" => after_call != nil}
        ]
      }
    end

    test "a live region that gets the success text: exit 0", %{root: root} do
      {output, code, _calls} = replay_up(root, live("Saved."), page("status", "Saved."))

      assert code == 0, output
    end

    test "a live region showing another text: exit 1 (exact, not a piece)", %{root: root} do
      {output, code, _calls} = replay_up(root, live("Saved."), page("status", "Not saved."))

      assert code == 1
      assert output =~ "ends without"
    end

    test "a heading is still matched by its name only", %{root: root} do
      entry = Map.put(complete(), "success", %{"role" => "heading", "name" => "Done"})
      {_output, code, _calls} = replay_up(root, entry, page("heading", "Not Done yet"))

      assert code == 1
    end

    # FAB-705.9 (R-U54): a success on the page before the first step counts only after it left.
    test "a success already there counts only after it left once", %{root: root} do
      here = %{"role" => "status", "text" => "Saved."}
      dom = fn extra -> [%{"role" => "button", "name" => "Add"}, Map.merge(here, extra)] end
      entry = live("Saved.")

      # a. present from the start and never leaves: fails, with the reason
      {output, code, _calls} = replay_up(root, entry, %{"dom" => dom.(%{})})
      assert code == 1
      assert output =~ "was already on the page before the first step and never left it"
      assert output =~ "the replay proves nothing"

      # b. present, leaves in a step and is back: passes
      {output, code, _calls} =
        replay_up(root, entry, %{"dom" => dom.(%{"hidden_after" => "click Add"})})

      assert code == 0, output

      # c. absent and shows up at the end: as before
      {output, code, _calls} =
        replay_up(root, entry, %{"done_after" => "click Add", "dom" => dom.(%{"after" => true})})

      assert code == 0, output
    end

    test "the text already on screen is reported satisfied before any step", %{root: root} do
      write_fake_playwright(root)

      driver = Application.app_dir(:factory, "priv/simulated_users/driver.mjs")

      {:ok, handle} =
        Playwright.open(
          driver: driver,
          cd: root,
          base_url: "http://x",
          env: [
            {"FAKE_LOG", Path.join(root, "calls.log")},
            {"FAKE_PAGE", Jason.encode!(page("status", "Saved.", nil))}
          ]
        )

      :ok = Playwright.goto(handle, "/")

      assert Playwright.satisfied?(handle, %{"role" => "status", "name" => "Saved."})
      refute Playwright.satisfied?(handle, %{"role" => "status", "name" => "Save"})
      Playwright.close(handle)
    end

    defp with_reference(reference), do: Map.put(complete(), "reference", reference)

    defp click(name, extra),
      do: Map.merge(%{"kind" => "click", "role" => "button", "name" => name}, extra)

    # The driver against a stand-in `playwright` in the project's node_modules (FAKE_PAGE
    # scripts the page, FAKE_LOG gets each call) and the smallest app that answers HTTP.
    defp replay_up(root, entry, page) do
      write_fake_playwright(root)
      log = Path.join(root, "calls.log")
      File.rm(log)

      File.write!(
        Path.join([root, "_management", "simulated_users", "tasks.json"]),
        Jason.encode!([entry])
      )

      driver = Application.app_dir(:factory, "priv/simulated_users/driver.mjs")

      {output, code} =
        System.cmd("node", [driver, "replay", "P1-U1"],
          cd: root,
          stderr_to_stdout: true,
          env: [
            {"FACTORY_APP_URL", serve()},
            {"FAKE_PAGE", Jason.encode!(page)},
            {"FAKE_LOG", log}
          ]
        )

      calls = if File.exists?(log), do: String.split(File.read!(log), "\n", trim: true), else: []
      {output, code, calls}
    end

    # The socket belongs to the test process: it closes, and the acceptor stops, with the test.
    defp serve do
      {:ok, socket} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}, active: false])
      {:ok, port} = :inet.port(socket)
      spawn(fn -> answer(socket) end)
      "http://127.0.0.1:#{port}"
    end

    defp answer(socket) do
      with {:ok, client} <- :gen_tcp.accept(socket) do
        :gen_tcp.recv(client, 0, 1000)
        :gen_tcp.send(client, "HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")
        :gen_tcp.close(client)
        answer(socket)
      end
    end

    defp write_fake_playwright(root) do
      dir = Path.join([root, "node_modules", "playwright"])
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "package.json"), ~s({"name": "playwright", "main": "index.js"}))

      File.write!(Path.join(dir, "index.js"), """
      const fs = require("fs");
      const script = JSON.parse(process.env.FAKE_PAGE || "{}");
      const calls = [];
      let doneAt = null;
      const log = (call) => {
        calls.push(call);
        if (call === script.done_after && doneAt === null) doneAt = Date.now();
        fs.appendFileSync(process.env.FAKE_LOG, call + "\\n");
      };
      // The success shows `delay_ms` after `done_after`; waitFor says "not there" without sleeping.
      const delay = script.delay_ms || 0;
      const shown = () => doneAt !== null && Date.now() >= doneAt + delay;
      const waitFor = async (options) => {
        log("waitFor " + options.state + " " + options.timeout);
        if (doneAt === null || delay > options.timeout) throw new Error("Timeout " + options.timeout + "ms exceeded");
        await new Promise((r) => setTimeout(r, Math.max(0, doneAt + delay - Date.now())));
      };
      const listeners = [];
      const open = async (message) => {
        const dialog = { message: () => message, accept: async () => log("accept"), dismiss: async () => log("dismiss") };
        if (listeners.length === 0) return log("dismiss"); // Playwright dismisses an unheard dialog
        for (const listener of listeners) await listener(dialog);
      };
      // `dom` mode: the page is a list of {role, name?, text?, after?}; a live role takes no name
      // from its text, as in a browser. An element with `after` shows once done_after happened.
      const LIVE = ["status", "alert", "log"];
      const accName = (e) => (LIVE.includes(e.role) ? e.name : (e.name ?? e.text));
      // `hidden_after`: the element is off the page while that call is the last one made.
      const visible = (e) => (!e.after || doneAt !== null) && e.hidden_after !== calls[calls.length - 1];
      const dloc = (els, label) => ({
        first: () => dloc(els, label),
        or: (other) => dloc([...els, ...other.els], label),
        filter: ({ hasText }) => dloc(els.filter((e) => hasText.test(e.text || "")), label),
        els,
        click: async () => log("click " + label),
        fill: async () => log("fill " + label),
        focus: async () => {},
        count: async () => els.filter(visible).length,
        waitFor: async (options) => {
          log("waitFor " + options.state + " " + options.timeout);
          if (!els.some(visible)) throw new Error("Timeout");
        },
      });
      const byRole = (role, options) =>
        dloc(script.dom.filter((e) => e.role === role && (!options || options.name === undefined || accName(e) === options.name)), options && options.name);
      const locator = (name) => ({
        first: () => locator(name),
        or: () => locator(name),
        click: async () => { log("click " + name); if (script.dialog) await open(script.dialog); },
        fill: async () => log("fill " + name),
        focus: async () => {},
        count: async () => (shown() ? 1 : 0),
        waitFor,
      });
      const page = {
        on: (event, listener) => { if (event === "dialog") listeners.push(listener); },
        goto: async () => log("goto"),
        reload: async (options) => {
          if (script.refuse_reload) throw new Error("reload refused");
          log("reload " + (options && options.timeout));
        },
        getByRole: (role, options) => (script.dom ? byRole(role, options) : locator(options.name)),
        getByLabel: (name) => locator(name),
        getByText: (name) => locator(name),
        keyboard: { press: async (key) => log("press " + key), type: async () => {} },
      };
      exports.chromium = { launch: async () => ({ newPage: async () => page, close: async () => {} }) };
      """)
    end
  end

  describe "planning_brief/3 for a page (FAB-705.8)" do
    test "the action list carries reload, and the dialog field and F5 are said" do
      brief = SimulatedUsers.planning_brief("P1", ["add a card"], :page)

      assert brief =~ ~s({"kind": "reload"})
      assert brief =~ ~s("dialog": "accept")
      assert brief =~ "F5"
    end

    test "a message in a live region is a status/alert success, with no aria-label for the script" do
      brief = SimulatedUsers.planning_brief("P1", ["add a card"], :page)

      assert brief =~ ~s({"role": "status", "name": "<the exact text>"})
      assert brief =~ "aria-label"
    end
  end
end
