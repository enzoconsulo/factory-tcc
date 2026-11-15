defmodule Factory.Criteria.SuiteTimeoutTest do
  @moduledoc """
  FAB-404.6 — the suite has its own timeout (10 min by default, `timeout_ms` per `ci.json`
  stage); an ordinary task criterion keeps the 120 s default.
  """

  use ExUnit.Case, async: true

  alias Factory.Criteria
  alias Factory.Criteria.Suite
  alias Factory.Tools.Command

  defp project(stages) do
    root = Path.join(System.tmp_dir!(), "suite-timeout-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "_management"))
    on_exit(fn -> File.rm_rf(root) end)

    File.write!(
      Path.join(root, "_management/ci.json"),
      Jason.encode!(%{"ecosystem" => "node", "stages" => stages})
    )

    root
  end

  defp task_criterion(command),
    do: %{text: "a task criterion", command: command, checked: false, implicit: false}

  test "without the field the implicit suite criterion carries 600_000 ms" do
    root = project([%{"name" => "tests", "command" => "npm test"}])

    assert [_task, %{implicit: true, timeout: 600_000}] =
             Suite.append([task_criterion("git status")], root, detect: false)
  end

  test "an ordinary task criterion carries no timeout: it keeps the command default of 120 s" do
    root = project([%{"name" => "tests", "command" => "npm test"}])

    assert [%{command: "git status"} = ordinary, _implicit] =
             Suite.append([task_criterion("git status")], root, detect: false)

    refute Map.has_key?(ordinary, :timeout)
    assert Command.default_timeout() == 120_000
  end

  test "timeout_ms on the tests stage replaces the default for the implicit criterion" do
    root = project([%{"name" => "tests", "command" => "npm test", "timeout_ms" => 1_000}])

    assert [%{implicit: true, timeout: 1_000}] = Suite.append([], root, detect: false)
  end

  test "a task criterion that IS a stage's command takes that stage's timeout" do
    root =
      project([
        %{"name" => "lint", "command" => "npm run lint", "timeout_ms" => 7_000},
        %{"name" => "tests", "command" => "npm test"}
      ])

    assert [%{timeout: 7_000}, %{timeout: 600_000}, _implicit] =
             Suite.append(
               [task_criterion("npm run lint"), task_criterion("npm test")],
               root,
               detect: false
             )
  end

  # FAB-407.16: a bad `timeout_ms` breaks the schema of `Factory.Management.CiFile`, so the whole
  # file is read as absent (and logged) instead of each reader picking what it understands. The
  # `write`/`edit` tools and the builder's commit refuse such a file before it gets here.
  @tag :capture_log
  test "a bad timeout_ms (zero, text) makes the file invalid: read as absent, never raised" do
    for bad <- [0, -5, "10", 1.5] do
      root = project([%{"name" => "tests", "command" => "npm test", "timeout_ms" => bad}])

      assert Suite.append([], root, detect: false) == [], inspect(bad)
    end
  end

  test "the declared timeout really stops a command that sleeps 10 s, in about 1 s" do
    root = project([%{"name" => "tests", "command" => "node sleep.js", "timeout_ms" => 1_000}])
    File.write!(Path.join(root, "sleep.js"), "setTimeout(() => {}, 10000)")

    started = System.monotonic_time(:millisecond)
    results = [] |> Suite.append(root, detect: false) |> Criteria.run(root)
    elapsed = System.monotonic_time(:millisecond) - started

    assert [%{state: :inconclusive, class: :environment}] = results
    # 1 s per run plus the single environment rerun (and node start-up on Windows, slow under the
    # full suite): without the timeout the two runs would take 20 s, and the default is 120 s
    assert elapsed < 15_000
  end
end
