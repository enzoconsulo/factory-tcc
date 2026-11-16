defmodule Factory.Conception.CaptureTest do
  @moduledoc """
  FAB-407.19: a style tile that loads a family from Google Fonts is only ready after the font, so
  the capture gives the browser a wait budget (`--virtual-time-budget`, the browser's own clock)
  before the screenshot. No browser and no network here: the browser is an injected runner.
  """

  use ExUnit.Case, async: true

  alias Factory.Conception.Capture

  @font_link ~s(<link href="https://fonts.googleapis.com/css2?family=Fraunces&display=swap" rel="stylesheet">)

  setup do
    root = Path.join(System.tmp_dir!(), "capture-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf(root) end)
    %{root: root}
  end

  defp page(root, head) do
    path = Path.join(root, "tile.html")
    File.write!(path, "<html><head>#{head}</head><body><h1>x</h1></body></html>")
    path
  end

  # A fake browser: records what it was given and writes the PNG only once its clock, which
  # starts at zero, has run through the whole budget it received (zero when none).
  defp browser(test_pid) do
    fn _exe, args, timeout_ms ->
      budget = Enum.find_value(args, 0, &budget_of/1)
      "--screenshot=" <> png = Enum.find(args, &String.starts_with?(&1, "--screenshot="))
      send(test_pid, {:browser, %{budget: budget, clock_at_png: budget, timeout: timeout_ms}})
      File.write!(png, "png")
      :ok
    end
  end

  defp budget_of(arg) do
    case Regex.run(~r/^--virtual-time-budget=(\d+)$/, arg) do
      [_, ms] -> String.to_integer(ms)
      nil -> nil
    end
  end

  defp capture(html, opts) do
    defaults = [browser: "fake-browser", runner: browser(self()), online?: fn -> true end]
    Capture.png_with_notes(html, Path.rootname(html) <> ".png", Keyword.merge(defaults, opts))
  end

  test "a page with a Google Fonts link waits the budget before the PNG", %{root: root} do
    html = page(root, @font_link)
    assert Capture.web_fonts?(html)

    assert {:ok, png, []} = capture(html, font_wait_ms: 7_000)
    assert File.exists?(png)

    assert_received {:browser, %{budget: 7_000, clock_at_png: at, timeout: timeout}}
    assert at >= 7_000, "the PNG came out before the font budget ran out"
    assert timeout > 7_000, "the session would be killed before the budget"
  end

  test "a page without web fonts is captured with no wait", %{root: root} do
    html = page(root, "<style>h1{font-family:Georgia,serif}</style>")
    refute Capture.web_fonts?(html)

    assert {:ok, _png, []} = capture(html, font_wait_ms: 7_000)
    assert_received {:browser, %{budget: 0}}
  end

  test "without network the capture does not fail: fallback font, and a note says so", %{
    root: root
  } do
    html = page(root, @font_link)

    assert {:ok, png, [:font_fallback]} =
             capture(html, font_wait_ms: 7_000, online?: fn -> false end)

    assert File.exists?(png)
  end

  test "png/3 keeps its contract: {:ok, png} or an error, never the notes", %{root: root} do
    html = page(root, @font_link)
    opts = [browser: "fake-browser", runner: browser(self()), online?: fn -> false end]
    assert {:ok, png} = Capture.png(html, Path.rootname(html) <> ".png", opts)
    assert File.exists?(png)
  end

  test "args/3 carries the budget only when one is given" do
    assert "--virtual-time-budget=5000" in Capture.args("t.html", "t.png", font_wait_ms: 5_000)
    refute Enum.any?(Capture.args("t.html", "t.png", []), &(&1 =~ "virtual-time"))
  end
end
