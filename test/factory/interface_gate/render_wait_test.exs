defmodule Factory.InterfaceGate.RenderWaitTest do
  @moduledoc """
  The rendered-page check waits for the app to paint before it measures (FAB-705.5, R-U55):
  an app that mounts after the `load` event is not an empty area; a page empty for good still is.
  """

  # Wall-clock timing assertion: the serial phase of ExUnit runs it with no concurrent browser.
  use ExUnit.Case, async: false

  alias Factory.Conception.Capture
  alias Factory.InterfaceGate

  @fixtures Path.expand("../../support/fixtures/interface_gate", __DIR__)
  @render_ms 5000

  defp check(name) do
    InterfaceGate.check(Path.join(@fixtures, name),
      root: @fixtures,
      detector: false,
      widths: [390]
    )
  end

  if Capture.browser() do
    test "an app that mounts 1500 ms after the load has no empty-area" do
      assert {:ok, %{findings: findings, unavailable: []}} = check("late-root.html")
      assert Enum.filter(findings, &(&1.rule == "empty-area")) == []
    end

    test "a page empty for good keeps the empty-area, and the wait is bounded" do
      # The baseline (a page painted at once) carries the browser start-up, so the bound isolates the wait.
      {base, {:ok, _}} = :timer.tc(fn -> check("painted-root.html") end)
      {micros, result} = :timer.tc(fn -> check("never-root.html") end)

      assert {:ok, %{findings: findings, unavailable: []}} = result
      assert Enum.any?(findings, &(&1.rule == "empty-area"))
      assert micros < base + (@render_ms + 3000) * 1000
    end
  end
end
