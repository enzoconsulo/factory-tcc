defmodule Factory.Conception.CaptureTest do
  @moduledoc """
  FAB-407.19: a style tile that loads a family from Google Fonts is only ready after the font, so
  the capture gives the browser a wait budget (`--virtual-time-budget`, the browser's own clock)
  before the screenshot. Whether the font arrived is the browser's answer too (a probe page with
  the same links, read back from its DOM dump): the factory opens no socket of its own. No
  browser and no network here: the browser is an injected runner that plays the network.
  """

  use ExUnit.Case, async: true

  alias Factory.Conception.Capture

  @font_href "https://fonts.googleapis.com/css2?family=Fraunces&display=swap"
  @font_link ~s(<link href="#{@font_href}" rel="stylesheet">)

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

  # A fake browser on a fake network (`:up`, `:down`, or `:mute`, a browser that dumps nothing).
  # A screenshot run records what it was given and writes the PNG only once its clock, which
  # starts at zero, has run through the whole budget it received (zero when none). A DOM-dump
  # run is the font probe: it reads the probe page and answers as the real browser does.
  defp browser(test_pid, network) do
    fn _exe, args, timeout_ms ->
      if "--dump-dom" in args,
        do: probe(test_pid, network, args),
        else: shot(test_pid, args, timeout_ms)
    end
  end

  defp shot(test_pid, args, timeout_ms) do
    budget = option(args, "--font-wait") || 0
    png = option(args, "--screenshot")

    send(
      test_pid,
      {:browser,
       %{
         budget: budget,
         clock_at_png: budget,
         timeout: timeout_ms,
         script_timeout: option(args, "--timeout")
       }}
    )

    File.write!(png, "png")
    {"", 0}
  end

  defp probe(test_pid, network, args) do
    page = args |> List.last() |> local_path() |> File.read!()
    send(test_pid, {:probe, %{budget: Enum.find_value(args, 0, &budget_of/1), page: page}})

    case network do
      :up -> {~s(<html data-fonts="loaded"><head></head><body></body></html>), 0}
      :down -> {~s(<html data-fonts="failed"><head></head><body></body></html>), 0}
      :mute -> {"", 1}
    end
  end

  # The value after `name` in the script's arguments (`--font-wait 7000`), as an integer when it
  # is one.
  defp option(args, name) do
    case Enum.drop_while(args, &(&1 != name)) do
      [_, value | _] ->
        case Integer.parse(value) do
          {n, ""} -> n
          _ -> value
        end

      _ ->
        nil
    end
  end

  defp local_path("file:///" <> rest),
    do: if(rest =~ ~r/^[A-Za-z]:/, do: rest, else: "/" <> rest)

  defp budget_of(arg) do
    case Regex.run(~r/^--virtual-time-budget=(\d+)$/, arg) do
      [_, ms] -> String.to_integer(ms)
      nil -> nil
    end
  end

  defp capture(html, opts) do
    {network, opts} = Keyword.pop(opts, :network, :up)
    defaults = [browser: "fake-browser", runner: browser(self(), network)]
    Capture.png_with_notes(html, Path.rootname(html) <> ".png", Keyword.merge(defaults, opts))
  end

  test "a page with a Google Fonts link waits the budget before the PNG", %{root: root} do
    html = page(root, @font_link)
    assert Capture.web_fonts?(html)

    assert {:ok, png, []} = capture(html, font_wait_ms: 7_000)
    assert File.exists?(png)

    assert_received {:browser,
                     %{budget: 7_000, clock_at_png: at, timeout: timeout, script_timeout: script}}

    assert at >= 7_000, "the PNG came out before the font budget ran out"
    assert timeout > 7_000, "the session would be killed before the budget"
    assert script == timeout, "the script's own deadline is not the capture's"
  end

  test "a page without web fonts is captured with no wait and no probe", %{root: root} do
    html = page(root, "<style>h1{font-family:Georgia,serif}</style>")
    refute Capture.web_fonts?(html)

    assert {:ok, _png, []} = capture(html, font_wait_ms: 7_000)
    assert_received {:browser, %{budget: 0}}
    refute_received {:probe, _}
  end

  test "without network the capture does not fail: fallback font, and a note says so", %{
    root: root
  } do
    html = page(root, @font_link)

    assert {:ok, png, [:font_fallback]} = capture(html, font_wait_ms: 7_000, network: :down)
    assert File.exists?(png)
  end

  test "the font check is the browser's: the probe carries the tile's links and the budget", %{
    root: root
  } do
    html = page(root, @font_link)
    assert {:ok, _png, []} = capture(html, font_wait_ms: 7_000)

    assert_received {:probe, %{budget: 7_000, page: probe}}
    assert probe =~ @font_href, "the probe does not load the font the tile links"
    assert probe =~ "data-fonts"
  end

  test "a browser that gives no answer leaves the font unconfirmed: the note says fallback", %{
    root: root
  } do
    html = page(root, @font_link)
    assert {:ok, png, [:font_fallback]} = capture(html, font_wait_ms: 7_000, network: :mute)
    assert File.exists?(png)
  end

  test "the probe carries the stylesheets and the direct font files, never the tile" do
    gstatic = "https://fonts.gstatic.com/s/fraunces/v31/a.woff2"

    probe =
      Capture.probe_page(
        ~s|<html><head>#{@font_link}<style>@font-face{src:url(#{gstatic})}</style></head>| <>
          ~s(<body><h1>secret tile text</h1></body></html>)
      )

    assert probe =~ ~s(<link rel="stylesheet" href="#{@font_href}">)
    assert probe =~ ~s[src:url(#{gstatic})]
    refute probe =~ "secret tile text"
  end

  test "png/3 keeps its contract: {:ok, png} or an error, never the notes", %{root: root} do
    html = page(root, @font_link)
    opts = [browser: "fake-browser", runner: browser(self(), :down)]
    assert {:ok, png} = Capture.png(html, Path.rootname(html) <> ".png", opts)
    assert File.exists?(png)
  end

  test "args/3 carries the font wait only when one is given, and the deadline grows by it" do
    args = Capture.args("t.html", "t.png", font_wait_ms: 5_000)

    assert ["--font-wait", "5000"] ==
             Enum.drop_while(args, &(&1 != "--font-wait")) |> Enum.take(2)

    assert ["--timeout", "65000"] == Enum.drop_while(args, &(&1 != "--timeout")) |> Enum.take(2)
    refute "--font-wait" in Capture.args("t.html", "t.png", [])
  end

  # R-U20: the page is laid out at the viewport asked (DevTools), never cropped from a wider
  # window; a failure is an error and no image.
  test "no node: the capture fails and leaves no PNG", %{root: root} do
    html = page(root, "")
    png = Path.rootname(html) <> ".png"
    File.write!(png, "stale")

    assert {:error, {:capture_failed, _reason}} =
             Capture.png(html, png, browser: "C:/any/browser.exe", node: "no-such-node-r-u20")

    refute File.exists?(png)
  end

  if Capture.browser() do
    # The first pixel of a PNG and its size: IHDR, then the IDAT inflated; the first pixel of
    # the first row is raw in every filter (it has no neighbour).
    defp png_info(path) do
      <<137, 80, 78, 71, 13, 10, 26, 10, rest::binary>> = File.read!(path)
      chunks = png_chunks(rest)
      <<width::32, height::32, _::binary>> = :proplists.get_value("IHDR", chunks)
      idat = for {"IDAT", data} <- chunks, into: "", do: data
      <<_filter, r, g, b, _::binary>> = :zlib.uncompress(idat)
      {width, height, {r, g, b}}
    end

    defp png_chunks(
           <<size::32, type::binary-4, data::binary-size(size), _crc::32, rest::binary>>
         ),
         do: [{type, data} | png_chunks(rest)]

    defp png_chunks(_end), do: []

    for {width, height} <- [{360, 640}, {768, 640}, {1280, 800}] do
      test "the page is laid out at exactly #{width}x#{height}", %{root: root} do
        {width, height} = {unquote(width), unquote(height)}
        html = Path.join(root, "media.html")

        File.write!(
          html,
          "<style>html{background:#f00} @media (width:#{width}px) and (height:#{height}px)" <>
            "{html{background:#0f0}}</style>"
        )

        png = Path.join(root, "media.png")
        assert {:ok, ^png} = Capture.png(html, png, viewport: {width, height})
        assert {^width, ^height, {0, 255, 0}} = png_info(png)
      end
    end

    test "a URL that does not answer fails within the deadline and leaves no PNG", %{root: root} do
      {:ok, socket} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(socket)
      :ok = :gen_tcp.close(socket)
      png = Path.join(root, "closed.png")

      {micros, result} =
        :timer.tc(fn -> Capture.png("http://127.0.0.1:#{port}/", png, viewport: {375, 900}) end)

      assert {:error, {:capture_failed, _reason}} = result
      assert micros < 60_000_000
      refute File.exists?(png)
    end
  end
end
