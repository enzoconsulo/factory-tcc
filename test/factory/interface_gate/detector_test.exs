defmodule Factory.InterfaceGate.DetectorTest do
  @moduledoc """
  The pattern detector half of the interface gate (`Factory.InterfaceGate.Detector`): its json
  read with the real output of `impeccable detect --json` (16/11), exit 0 and 2 as success, and
  every other end as `unavailable`, never as a failure.
  """

  use ExUnit.Case, async: true

  alias Factory.InterfaceGate
  alias Factory.InterfaceGate.Detector

  @fixture Path.expand("../../support/fixtures/interface_gate/detector-impeccable.json", __DIR__)

  setup do
    dir = Path.join(System.tmp_dir!(), "gate-detector-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  # A stand-in for `npx impeccable`: prints `output` and exits with `code`.
  defp fake!(dir, output, code) do
    out = Path.join(dir, "out.txt")
    File.write!(out, output)
    script = Path.join(dir, "fake-detector.js")

    File.write!(
      script,
      "process.stdout.write(require('fs').readFileSync(#{Jason.encode!(out)}));" <>
        "process.exitCode = #{code};\n"
    )

    {"node", [script]}
  end

  defp check(dir, detector),
    do: InterfaceGate.check(dir, root: dir, detector: detector, pages: [])

  test "the detector's json becomes findings with rule, severity, file, line and detail" do
    assert {:ok, list} = @fixture |> File.read!() |> Detector.parse()
    assert length(list) == 51

    assert %{rule: "hard-offset-shadow", severity: "advisory", file: file, line: line} =
             finding = Enum.find(list, &(&1.rule == "hard-offset-shadow"))

    assert is_binary(file) and is_integer(line)
    assert finding.detail =~ "Hard offset shadow"
  end

  test "exit 2 (findings) is a success: the findings come back, nothing unavailable", %{dir: dir} do
    assert {:ok, %{findings: findings, unavailable: []}} =
             check(dir, fake!(dir, File.read!(@fixture), 2))

    assert length(findings) == 51
    assert Enum.any?(findings, &(&1.rule == "cream-palette"))
    # No rule of the fixture is of severity error, so none blocks by default.
    refute Enum.any?(findings, & &1.blocking)
  end

  test "npm's warnings around the json do not hide it", %{dir: dir} do
    output = "npm warn exec The following package was not found\n" <> File.read!(@fixture)

    assert {:ok, %{findings: [_ | _], unavailable: []}} = check(dir, fake!(dir, output, 2))
  end

  test "exit 0 with an empty list is a clean pass", %{dir: dir} do
    assert {:ok, %{findings: [], unavailable: []}} = check(dir, fake!(dir, "[]\n", 0))
  end

  test "a missing npx is unavailable, never a blocking finding", %{dir: dir} do
    detector = {"no-such-npx-#{System.unique_integer([:positive])}", ["--yes", "impeccable"]}

    assert {:ok, %{findings: [], unavailable: [reason]}} = check(dir, detector)
    assert reason =~ "detector"
  end

  test "exit 1 of the detector is unavailable, never a failure", %{dir: dir} do
    detector = fake!(dir, "npm error network ENOTFOUND registry.npmjs.org\n", 1)

    assert {:ok, %{findings: [], unavailable: [reason]}} = check(dir, detector)
    assert reason =~ "exited with 1"
  end

  test "output that is not the detector's json is unavailable", %{dir: dir} do
    assert {:ok, %{findings: [], unavailable: [reason]}} =
             check(dir, fake!(dir, "not json at all\n", 2))

    assert reason =~ "unreadable"
  end

  test "the real command pins the version and runs with DO_NOT_TRACK" do
    assert {"npx", ["--yes", "impeccable@4.9.2"]} = Detector.command()
    assert {"DO_NOT_TRACK", "1"} in Detector.env()
  end
end
