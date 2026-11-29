defmodule Factory.InterfaceGate.DevtoolsPortTest do
  @moduledoc """
  `devtoolsEndpoint` of `priv/interface_gate/check.mjs` (FAB-404.10), without a browser: the
  `DevToolsActivePort` file read while the browser still holds it (`EBUSY` on Windows) is "not
  ready yet", never an unavailable browser. A directory under that name is the deterministic
  stand-in for the busy file: `readFileSync` fails with `EISDIR`.
  """

  use ExUnit.Case, async: true

  alias Factory.Tools.Command

  @moduletag :tmp_dir

  @script Application.app_dir(:factory, "priv/interface_gate/check.mjs")

  @driver """
  import { mkdirSync, rmSync, writeFileSync } from "node:fs";
  import { join } from "node:path";
  import { pathToFileURL } from "node:url";

  const [script, scenario, profile] = process.argv.slice(2);
  const { devtoolsEndpoint } = await import(pathToFileURL(script).href);
  const file = join(profile, "DevToolsActivePort");
  let child = { exitCode: null };
  let limit = 3000;

  if (scenario === "busy-then-ready") {
    mkdirSync(file);
    setTimeout(() => {
      rmSync(file, { recursive: true });
      writeFileSync(file, "9222\\n/devtools/browser/abc\\n");
    }, 300);
  } else if (scenario === "never-readable") {
    mkdirSync(file);
    limit = 500;
  } else if (scenario === "never-written") {
    limit = 500;
  } else if (scenario === "exited") {
    child = { exitCode: 1 };
  }

  const started = Date.now();
  try {
    const url = await devtoolsEndpoint(profile, child, Date.now() + limit);
    console.log(JSON.stringify({ url, ms: Date.now() - started }));
  } catch (error) {
    console.log(JSON.stringify({ error: error.message, ms: Date.now() - started }));
  }
  """

  defp endpoint(tmp, scenario) do
    driver = Path.join(tmp, "driver.mjs")
    profile = Path.join(tmp, "profile")
    File.write!(driver, @driver)
    File.mkdir_p!(profile)

    assert {:ok, %{code: 0, stdout: out}} =
             Command.run(tmp, "node", [driver, @script, scenario, profile])

    out |> String.trim() |> Jason.decode!()
  end

  test "a port file that cannot be read yet is waited for", %{tmp_dir: tmp} do
    assert %{"url" => "ws://127.0.0.1:9222/devtools/browser/abc"} =
             endpoint(tmp, "busy-then-ready")
  end

  test "a port file never readable fails in time and says why", %{tmp_dir: tmp} do
    assert %{"error" => error} = endpoint(tmp, "never-readable")
    assert error =~ "the browser did not open its DevTools port in time: "
    assert error =~ "EISDIR"
  end

  test "a port file never written fails with the message of before, byte for byte",
       %{tmp_dir: tmp} do
    assert %{"error" => "the browser did not open its DevTools port in time"} =
             endpoint(tmp, "never-written")
  end

  test "a browser that exited fails at once", %{tmp_dir: tmp} do
    assert %{"error" => "the browser exited with 1", "ms" => ms} = endpoint(tmp, "exited")
    assert ms < 100
  end
end
