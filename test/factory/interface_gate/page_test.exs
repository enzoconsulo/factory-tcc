defmodule Factory.InterfaceGate.PageTest do
  @moduledoc """
  The rendered-page half of the interface gate (`priv/interface_gate/check.mjs`), on the pages
  of the 16/11 test: the checkout whose main button covers the order summary at 390 px, the one
  that does not, and a block 60% empty.

  Like the capture test of the conception, these need Edge or Chrome: without one the check is
  `unavailable`, and that is what is asserted.
  """

  use ExUnit.Case, async: true

  alias Factory.Conception.Capture
  alias Factory.InterfaceGate
  alias Factory.InterfaceGate.Page

  @fixtures Path.expand("../../support/fixtures/interface_gate", __DIR__)

  defp page(name), do: Path.join(@fixtures, name)

  defp check(name), do: InterfaceGate.check(page(name), root: @fixtures, detector: false)

  defp blocking(findings), do: Enum.filter(findings, & &1.blocking)

  if Capture.browser() do
    test "the sonnet checkout at 390 px: the main button covers the summary, and it blocks" do
      assert {:ok, %{findings: findings, unavailable: []}} = check("checkout-sonnet.html")

      assert [_ | _] = overlaps = Enum.filter(blocking(findings), &(&1.rule == "overlap"))
      assert Enum.all?(overlaps, &(&1.detail =~ "390x844"))
      assert Enum.any?(overlaps, &(&1.detail =~ "btn-primary" and &1.detail =~ "Resumo"))
      assert Enum.all?(overlaps, &(&1.file == page("checkout-sonnet.html")))
    end

    test "the opus checkout has no blocking finding" do
      assert {:ok, %{findings: findings, unavailable: []}} = check("checkout-opus.html")
      assert blocking(findings) == []
    end

    test "a block 60% empty is a blocking empty-area" do
      assert {:ok, %{findings: findings, unavailable: []}} = check("empty-60.html")

      assert [%{rule: "empty-area", severity: "error", detail: detail} | _] = blocking(findings)
      assert detail =~ "60% empty"
    end

    # FAB-404.10 (R-U10): the shapes of React Native Web the 1st and 2nd milestones of the phone
    # app met, measured at 390 px only.
    defp phone(name),
      do: InterfaceGate.check(page(name), root: @fixtures, detector: false, widths: [390])

    defp rule(findings, id), do: Enum.filter(findings, &(&1.rule == id))

    test "a full-screen layer out of the flow that paints nothing is not an empty area" do
      assert {:ok, %{findings: findings, unavailable: []}} = phone("layer-empty.html")
      assert rule(findings, "empty-area") == []
    end

    test "an empty block in the flow is still a blocking empty-area" do
      assert {:ok, %{findings: findings, unavailable: []}} = phone("flow-empty.html")

      assert [%{severity: "error", blocking: true, detail: detail}] = rule(findings, "empty-area")
      assert detail =~ "section.hole"
    end

    # R-U51: a page that fits the screen does not fail on the leftover of its own height.
    defp wide(name),
      do: InterfaceGate.check(page(name), root: @fixtures, detector: false, widths: [1280])

    test "a page that fits the screen: empty rows only warn" do
      for name <- ["fits-short.html", "fits-footer.html"] do
        assert {:ok, %{findings: findings, unavailable: []}} = wide(name)
        assert [%{severity: "warning", blocking: false, detail: d}] = rule(findings, "empty-area")
        assert d =~ "fits the screen"
      end
    end

    test "the same block followed by content that scrolls is still an error" do
      assert {:ok, %{findings: findings}} = wide("fits-scrolls.html")
      assert [%{severity: "error"} | _] = rule(findings, "empty-area")
    end

    test "a page that fits, with the content rows empty on the side, is an error" do
      assert {:ok, %{findings: findings}} = wide("fits-narrow.html")
      assert [%{severity: "error"}] = rule(findings, "empty-area")
    end

    test "a page that fits with a block that paints nothing is an error" do
      assert {:ok, %{findings: findings}} = wide("flow-empty.html")
      assert [%{severity: "error"}] = rule(findings, "empty-area")
    end

    test "text cut on the right by a root that hides its overflow is a clipped-text warning" do
      assert {:ok, %{findings: findings, unavailable: []}} = phone("clipped-cut.html")

      assert [%{severity: "warning", blocking: false, detail: detail}] =
               rule(findings, "clipped-text")

      assert detail =~ ~s(text "Finished" is cut on the right: )
      assert detail =~ "hidden by div#root"
      assert rule(findings, "overflow-x") == []
    end

    # R-U18: the nearest ancestor that hides the overflow is wider than the screen; the root,
    # further up, is the one that cuts.
    test "text cut by an ancestor that is not the nearest one is a clipped-text warning" do
      assert {:ok, %{findings: findings, unavailable: []}} =
               InterfaceGate.check(page("clipped-nested-cut.html"),
                 root: @fixtures,
                 detector: false,
                 widths: [360]
               )

      assert [%{severity: "warning", blocking: false, detail: detail}] =
               rule(findings, "clipped-text")

      assert detail =~ ~s(text "Finished" is cut on the right: )
      assert detail =~ "hidden by div#root"
    end

    test "no clipped-text when the same column fits the screen" do
      assert {:ok, %{findings: findings, unavailable: []}} =
               InterfaceGate.check(page("clipped-nested-inside.html"),
                 root: @fixtures,
                 detector: false,
                 widths: [360]
               )

      assert rule(findings, "clipped-text") == []
    end

    for {name, why} <- [
          {"clipped-ellipsis.html", "the label ends in an ellipsis"},
          {"clipped-scroller.html", "the row is in a container that scrolls sideways"},
          {"clipped-offscreen.html", "the whole panel is out of sight"}
        ] do
      test "no clipped-text when #{why}" do
        assert {:ok, %{findings: findings, unavailable: []}} = phone(unquote(name))
        assert rule(findings, "clipped-text") == []
      end
    end

    # FAB-404.14 (R-Z63): text outside the DESIGN.md fonts, or in one that did not load.
    defp fonts(name, fonts) do
      {:ok, %{findings: findings, unavailable: []}} =
        InterfaceGate.check(page(name),
          root: @fixtures,
          detector: false,
          widths: [1280],
          fonts: fonts
        )

      rule(findings, "font-outside-contract")
    end

    test "text in a listed, available font: no font finding" do
      assert fonts("font-arial.html", ["Arial"]) == []
    end

    test "text in the browser's default font, outside the list: one blocking finding" do
      assert [%{detail: detail, blocking: true}] = fonts("font-default.html", ["Arial"])
      assert detail =~ "motivo: fora"
    end

    test "a listed font that did not load: one finding, not loaded" do
      assert [%{detail: detail}] = fonts("font-missing.html", ["Alegreya Sans"])
      assert detail =~ "motivo: não carregada"
    end

    test "without the list the rule does not run" do
      assert fonts("font-default.html", []) == []
    end
  else
    test "without Edge or Chrome the rendered page is unavailable, never a failure" do
      assert {:ok, %{findings: [], unavailable: [reason]}} = check("checkout-sonnet.html")
      assert reason =~ "browser"
    end
  end

  test "without node the rendered page is unavailable" do
    assert {:ok, %{findings: [], unavailable: [reason]}} =
             InterfaceGate.check(page("empty-60.html"),
               root: @fixtures,
               detector: false,
               node: "no-such-node-#{System.unique_integer([:positive])}",
               browser: "C:/any/browser.exe"
             )

    assert reason =~ "node"
  end

  test "both widths are measured" do
    assert Page.viewports() == ["1280x800", "390x844"]
  end
end
