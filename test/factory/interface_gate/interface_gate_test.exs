defmodule Factory.InterfaceGateTest do
  @moduledoc """
  What blocks in the interface gate (`Factory.InterfaceGate`): the configured list, the warning
  half of `empty-area`, and the written exception of `_management/interface-gate.json`, which
  takes a finding out only with a reason.
  """

  use ExUnit.Case, async: true

  alias Factory.InterfaceGate

  setup do
    dir = Path.join(System.tmp_dir!(), "gate-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp detector!(dir, findings) do
    out = Path.join(dir, "out.json")
    File.write!(out, Jason.encode!(findings))
    script = Path.join(dir, "fake-detector.js")

    File.write!(
      script,
      "process.stdout.write(require('fs').readFileSync(#{Jason.encode!(out)}));" <>
        "process.exitCode = 2;\n"
    )

    {"node", [script]}
  end

  defp finding(rule, severity) do
    %{
      "antipattern" => rule,
      "name" => rule,
      "severity" => severity,
      "category" => "quality",
      "file" => "index.html",
      "line" => 12,
      "snippet" => "a snippet"
    }
  end

  defp exception!(dir, ignore) do
    File.mkdir_p!(Path.join(dir, "_management"))

    File.write!(
      Path.join(dir, "_management/interface-gate.json"),
      Jason.encode!(%{"ignore" => ignore})
    )
  end

  defp check(dir, findings, opts \\ []) do
    InterfaceGate.check(
      "index.html",
      Keyword.merge([root: dir, detector: detector!(dir, findings), pages: []], opts)
    )
  end

  test "the detector's error rules block by default, warnings are listed and do not", %{dir: dir} do
    findings = [finding("script-error", "error"), finding("cream-palette", "warning")]

    assert {:ok, %{findings: [script, cream]}} = check(dir, findings)
    assert %{rule: "script-error", blocking: true, file: "index.html", line: 12} = script
    assert %{rule: "cream-palette", blocking: false} = cream
  end

  test "the default list: the three rendered-page rules and the detector's error severity" do
    assert InterfaceGate.default_blocking() ==
             ~w(overflow-x overlap empty-area script-error content-hidden-at-rest font-outside-contract)

    # the config list REPLACES the default: it must carry the font rule too
    assert "font-outside-contract" in InterfaceGate.blocking_rules()
  end

  test "the configured list decides what blocks", %{dir: dir} do
    findings = [finding("script-error", "error"), finding("cream-palette", "warning")]

    assert {:ok, %{findings: [script, cream]}} = check(dir, findings, blocking: ["cream-palette"])
    assert %{blocking: false} = script
    assert %{blocking: true} = cream
  end

  test "empty-area blocks only in its error half (above 50%)" do
    rules = InterfaceGate.default_blocking()

    assert InterfaceGate.blocking?(%{rule: "empty-area", severity: "error"}, rules)
    refute InterfaceGate.blocking?(%{rule: "empty-area", severity: "warning"}, rules)
    assert InterfaceGate.blocking?(%{rule: "overlap", severity: "error"}, rules)
  end

  test "an exception WITH a reason takes the finding out", %{dir: dir} do
    exception!(dir, [%{"rule" => "script-error", "reason" => "the approved direction"}])

    assert {:ok, %{findings: [%{rule: "cream-palette"}], unavailable: []}} =
             check(dir, [finding("script-error", "error"), finding("cream-palette", "warning")])
  end

  test "an exception WITHOUT a reason does not count", %{dir: dir} do
    exception!(dir, [%{"rule" => "script-error"}, %{"rule" => "script-error", "reason" => "  "}])

    assert {:ok, %{findings: [%{rule: "script-error", blocking: true}]}} =
             check(dir, [finding("script-error", "error")])
  end

  test "an unreadable exception file is unavailable and changes nothing", %{dir: dir} do
    File.mkdir_p!(Path.join(dir, "_management"))
    File.write!(Path.join(dir, "_management/interface-gate.json"), "{not json")

    assert {:ok, %{findings: [%{blocking: true}], unavailable: [reason]}} =
             check(dir, [finding("script-error", "error")])

    assert reason =~ "interface-gate.json"
  end

  test "the screen globs: the interface rule of the catalog plus html, jsx, vue and svelte" do
    paths =
      ~w(src/pages/Cart.tsx index.html a/b.css src/server/routes.ts c.vue d.svelte e.jsx lib/x.ex)

    assert InterfaceGate.screen_paths(paths, :web) ==
             ~w(src/pages/Cart.tsx index.html a/b.css c.vue d.svelte e.jsx)
  end
end
