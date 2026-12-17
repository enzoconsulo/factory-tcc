defmodule Factory.SimulatedUsers.Browser.PlaywrightTest do
  @moduledoc """
  FAB-705.4 (R-E4c): the Playwright adapter talks to `node <driver.mjs> session` over a `Port`,
  one JSON line per command and per answer, and leaves NO driver process alive after `close/1`,
  after a command that hit its ceiling, or after a session that raised.

  The driver here is the stub (`test/support/fixtures/simulated_users/stub_driver.mjs`): the
  same protocol, scripted screens, and it writes its own OS PID. The real driver's behaviour is
  proven with the yardstick app (Q17); here only its syntax (`node --check`).

  `SimulatedUsers.run/3` with this adapter and an unavailable browser is in
  `simulated_users_test.exs`.
  """

  use ExUnit.Case, async: true

  alias Factory.Provider.Fake
  alias Factory.SimulatedUsers.Browser.Playwright
  alias Factory.SimulatedUsers.Persona
  alias Factory.SimulatedUsers.Profile
  alias Factory.SimulatedUsers.Session
  alias Factory.Tools.ProcessTree

  @stub Path.expand("../../support/fixtures/simulated_users/stub_driver.mjs", __DIR__)
  @driver Path.expand("../../../priv/simulated_users/driver.mjs", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "playwright-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, pid_file: Path.join(dir, "driver.pid")}
  end

  defp opts(dir, pid_file, mode, extra \\ []) do
    [
      driver: @stub,
      cd: dir,
      base_url: "http://stub",
      env: [{"STUB_MODE", mode}, {"STUB_PID_FILE", pid_file}]
    ] ++ extra
  end

  defp os_pid(pid_file) do
    pid_file |> File.read!() |> String.trim() |> String.to_integer()
  end

  # `taskkill` returns before Windows drops the process from `tasklist`: a short wait.
  defp dead?(pid, tries \\ 20) do
    cond do
      not ProcessTree.alive?(pid) -> true
      tries == 0 -> false
      true -> Process.sleep(100) && dead?(pid, tries - 1)
    end
  end

  test "open, goto, snapshot, act, satisfied and close go and come back; close kills the driver",
       %{dir: dir, pid_file: pid_file} do
    assert {:ok, handle} = Playwright.open(opts(dir, pid_file, "ok"))
    pid = os_pid(pid_file)
    assert ProcessTree.alive?(pid)

    assert :ok = Playwright.goto(handle, "/")
    assert {:ok, ~s(button "Go")} = Playwright.snapshot(handle)
    refute Playwright.satisfied?(handle, %{"role" => "heading", "name" => "Done"})
    assert {:error, _} = Playwright.act(handle, %{"kind" => "click", "name" => "Nope"})
    assert :ok = Playwright.act(handle, %{"kind" => "click", "role" => "button", "name" => "Go"})
    assert Playwright.satisfied?(handle, %{"role" => "heading", "name" => "Done"})

    assert :ok = Playwright.close(handle)
    assert dead?(pid)
  end

  test "a driver that does not answer: the ceiling error, and its process is dead",
       %{dir: dir, pid_file: pid_file} do
    assert {:error, {:timeout, "open"}} =
             Playwright.open(opts(dir, pid_file, "hang", timeout_ms: 3_000))

    assert File.exists?(pid_file), "the stub did not start within the ceiling"
    assert dead?(os_pid(pid_file))
  end

  test "playwright_unavailable is {:error, :browser_unavailable}, with nothing left alive",
       %{dir: dir, pid_file: pid_file} do
    assert {:error, :browser_unavailable} = Playwright.open(opts(dir, pid_file, "unavailable"))
    assert dead?(os_pid(pid_file))
  end

  test "a session that raises in the middle leaves no driver alive",
       %{dir: dir, pid_file: pid_file} do
    {:ok, needle} = Fake.start(responder: fn _request -> raise "provider blew up" end)

    persona = %Persona{
      profile: %Profile{
        id: "u01",
        age_band: :"30-49",
        digital_familiarity: :high,
        hurry: :low,
        skepticism: :low,
        accessibility: :none,
        device: :desktop,
        audience: :target
      },
      narrative: "n",
      cannot: []
    }

    task = %{
      id: "T1",
      goal: "g",
      start_path: "/",
      success: %{"role" => "heading", "name" => "Done"}
    }

    assert_raise RuntimeError, "provider blew up", fn ->
      Session.run(persona, [task],
        browser: Playwright,
        browser_opts: opts(dir, pid_file, "ok"),
        needle: needle,
        model: "sonnet-5"
      )
    end

    assert dead?(os_pid(pid_file))
  end

  # Under a lower-case drive letter Node sees another tree (FAB-503.5, the vitest of R-Z13): the
  # driver gets the letter in upper case, as every port of `Factory.Tools.Command` does.
  @tag skip: not match?({:win32, _}, :os.type())
  test "the driver runs under the drive letter in upper case", %{dir: dir} do
    driver = Path.join(dir, "cwd_driver.mjs")

    File.write!(driver, """
    const answer = JSON.stringify({ error: process.cwd() });
    process.stdin.once("data", () => process.stdout.write(answer + "\\n"));
    """)

    <<drive::binary-size(1), rest::binary>> = Path.expand(dir)
    expected = String.upcase(drive) <> String.replace(rest, "/", "\\")

    assert {:error, {:driver, ^expected}} =
             Playwright.open(driver: driver, cd: String.downcase(drive) <> rest)
  end

  test "the real driver parses" do
    assert {_output, 0} = System.cmd("node", ["--check", @driver], stderr_to_stdout: true)
  end

  test "the real driver's replay without the app up exits 2 with app not reachable", %{dir: dir} do
    simulated = Path.join([dir, "_management", "simulated_users"])
    File.mkdir_p!(simulated)
    reference = [%{"kind" => "click", "role" => "button", "name" => "Go"}]

    File.write!(
      Path.join(simulated, "tasks.json"),
      Jason.encode!([
        %{
          "id" => "T1",
          "goal" => "go",
          "start_path" => "/",
          "success" => %{"role" => "heading", "name" => "Gone"},
          "reference" => reference
        }
      ])
    )

    assert {output, 2} =
             System.cmd("node", [@driver, "replay", "T1"],
               cd: dir,
               env: [{"FACTORY_APP_URL", "http://127.0.0.1:9"}],
               stderr_to_stdout: true
             )

    assert output =~ "app not reachable"
  end
end
