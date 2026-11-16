defmodule Factory.Conception.Capture do
  @moduledoc """
  Renders a local HTML file to a PNG with a headless Chromium-family browser (Edge or Chrome),
  for the style tiles of the conception summary (FAB-407.4, step F). `png/3` also renders a URL
  at a given viewport: the milestone review captures the running app at every width of the
  roadmap's `quality` (FAB-705.3).

  The project had no capture tool of its own (the only browser use is the Playwright canary,
  which is a fixture, not a service), so this is the smallest one that works with what a
  developer machine already has: no dependency, one `System.cmd/3` call.

  The browser is looked up in `config :factory, :conception_browser` (an explicit path, or
  `nil`/absent for auto-detection), then in the usual install locations, then in `PATH`.
  Returns `{:error, :browser_unavailable}` when there is none, and `{:error, {:capture_failed,
  detail}}` when it ran and produced no image - the caller records the absence and goes on,
  a missing preview never fails the conception.

  ## Web fonts (FAB-407.19)

  A style tile may load its families from Google Fonts, and the page is only ready once the
  font is. `png_with_notes/3` gives such a page a wait budget (`:font_wait_ms`), passed to the
  browser as `--virtual-time-budget`: the browser's clock runs through it, fetching what the
  page asks for, before the screenshot. Without network the capture does not fail: the PNG
  comes out with the fallback font and the note `:font_fallback` says so.

  Whether the font arrived is the browser's answer, never a socket of the factory's (no
  production source opens a connection by hand, `milestone_e2_test.exs`): a second, short run
  of the same browser opens a probe page with the tile's font links, which marks `data-fonts`
  on its root once every family has loaded or failed, and the mark is read back from the DOM
  dump (`--dump-dom`). No mark (a browser that crashed or dumped nothing) counts as not
  loaded: the note is absent only when the browser confirmed the font.
  """

  @viewport {1280, 800}
  @timeout_ms 60_000
  @font_wait_ms 8_000
  @font_hosts ["fonts.googleapis.com", "fonts.gstatic.com"]
  @font_url ~r{https://fonts\.(?:googleapis|gstatic)\.com/[^"'()\s<>]+}

  # The probe's script: once the page (and so its stylesheets) has loaded, every family the
  # stylesheets declared is loaded for real; `data-fonts` says whether all of them arrived.
  @probe_script """
  addEventListener("load", function () {
    var mark = function (v) { document.documentElement.setAttribute("data-fonts", v); };
    var families = Array.from(new Set(Array.from(document.fonts, function (f) {
      return f.family.replace(/"/g, "");
    })));
    if (!families.length) return mark("failed");
    Promise.all(families.map(function (f) { return document.fonts.load('16px "' + f + '"'); }))
      .then(function (sets) {
        var ok = sets.every(function (s) {
          return s.length > 0 && s.every(function (x) { return x.status === "loaded"; });
        });
        mark(ok ? "loaded" : "failed");
      }, function () { mark("failed"); });
  });
  """

  @candidates [
    "C:/Program Files (x86)/Microsoft/Edge/Application/msedge.exe",
    "C:/Program Files/Microsoft/Edge/Application/msedge.exe",
    "C:/Program Files/Google/Chrome/Application/chrome.exe",
    "C:/Program Files (x86)/Google/Chrome/Application/chrome.exe",
    "/usr/bin/google-chrome",
    "/usr/bin/chromium",
    "/usr/bin/chromium-browser",
    "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
  ]

  @path_names ~w[msedge chrome google-chrome chromium chromium-browser]

  @doc "The browser executable, or `nil` when there is none."
  @spec browser() :: String.t() | nil
  def browser do
    case Application.get_env(:factory, :conception_browser) do
      path when is_binary(path) ->
        if File.exists?(path), do: path

      _auto ->
        Enum.find(@candidates, &File.exists?/1) ||
          Enum.find_value(@path_names, &System.find_executable/1)
    end
  end

  @doc "Renders `html_path` to `png_path` (1280x800). The PNG must exist and be non-empty."
  @spec png(Path.t(), Path.t()) :: {:ok, Path.t()} | {:error, term()}
  def png(html_path, png_path), do: png(html_path, png_path, [])

  @doc """
  Renders `target` to `png_path`. `target` is a local file (as in `png/2`) or an `http(s)://`
  URL, which goes as it is (the milestone review captures the running app, FAB-705.3). Option
  `viewport: {width, height}` (default `{1280, 800}`).
  """
  @spec png(Path.t() | String.t(), Path.t(), keyword()) :: {:ok, Path.t()} | {:error, term()}
  def png(target, png_path, opts) do
    case png_with_notes(target, png_path, opts) do
      {:ok, png, _notes} -> {:ok, png}
      {:error, _reason} = error -> error
    end
  end

  @doc """
  Like `png/3`, and says what the image lacks: `{:ok, png, notes}`, where `notes` is `[]` or
  `[:font_fallback]` (the page links web fonts and the browser did not confirm they arrived).
  A local page that links Google Fonts gets the wait budget `:font_wait_ms` (default
  #{@font_wait_ms}) and, after the screenshot, the font probe (see the module doc).

  Options for tests: `:browser` (the executable, skipping the lookup) and `:runner` (a
  function `(exe, args, timeout_ms)` running the browser, answering as `System.cmd/3` does).
  """
  @spec png_with_notes(Path.t() | String.t(), Path.t(), keyword()) ::
          {:ok, Path.t(), [atom()]} | {:error, term()}
  def png_with_notes(target, png_path, opts \\ []) do
    case Keyword.get_lazy(opts, :browser, &browser/0) do
      nil -> {:error, :browser_unavailable}
      exe -> render_with_fonts(exe, target, png_path, opts)
    end
  end

  @doc "Whether the local page `target` loads a family from Google Fonts (a URL is never read)."
  @spec web_fonts?(Path.t() | String.t()) :: boolean()
  def web_fonts?("http://" <> _), do: false
  def web_fonts?("https://" <> _), do: false

  def web_fonts?(path) do
    case File.read(path) do
      {:ok, html} -> Enum.any?(@font_hosts, &String.contains?(html, &1))
      {:error, _reason} -> false
    end
  end

  defp render_with_fonts(exe, target, png_path, opts) do
    if web_fonts?(target) do
      opts = Keyword.put(opts, :font_wait_ms, Keyword.get(opts, :font_wait_ms, @font_wait_ms))

      with {:ok, png} <- render(exe, target, png_path, opts),
           do: {:ok, png, font_notes(fonts_loaded?(exe, target, opts))}
    else
      with {:ok, png} <- render(exe, target, png_path, Keyword.delete(opts, :font_wait_ms)),
           do: {:ok, png, []}
    end
  end

  defp font_notes(true = _loaded), do: []
  defp font_notes(false = _loaded), do: [:font_fallback]

  # The browser's answer on the fonts of the local page `target`: true only when it confirmed
  # them. The probe gets the same wait budget as the screenshot.
  defp fonts_loaded?(exe, target, opts) do
    dir = Path.join(System.tmp_dir!(), "factory-font-probe-#{System.unique_integer([:positive])}")
    probe = Path.join(dir, "probe.html")

    try do
      File.mkdir_p!(dir)
      File.write!(probe, probe_page(File.read!(target)))

      args =
        [
          "--headless",
          "--disable-gpu",
          "--no-first-run",
          "--user-data-dir=#{Path.join(dir, "profile")}",
          "--dump-dom"
        ] ++ font_wait(Keyword.fetch!(opts, :font_wait_ms)) ++ [location(probe)]

      case run(exe, args, Keyword.fetch!(opts, :font_wait_ms), opts) do
        {:ok, {dom, _status}} when is_binary(dom) -> dom =~ ~s(data-fonts="loaded")
        _no_answer -> false
      end
    rescue
      _unwritable in File.Error -> false
    after
      _ = File.rm_rf(dir)
    end
  end

  @doc """
  The font probe for a page whose HTML is `html` (pure, for tests): the page's Google Fonts
  stylesheets as `<link>`s, its direct font files as `@font-face`, and the script that marks
  `data-fonts="loaded"` (or `"failed"`) on the root once every family has been loaded.
  """
  @spec probe_page(String.t()) :: String.t()
  def probe_page(html) do
    {sheets, files} =
      @font_url
      |> Regex.scan(html)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.split_with(&String.contains?(&1, "fonts.googleapis.com"))

    links = Enum.map_join(sheets, &~s(<link rel="stylesheet" href="#{&1}">))

    faces =
      files
      |> Enum.with_index(1)
      |> Enum.map_join(fn {url, n} ->
        ~s[@font-face{font-family:"probe #{n}";src:url(#{url})}]
      end)

    "<!doctype html><html><head>#{links}<style>#{faces}</style>" <>
      "<script>#{@probe_script}</script></head><body></body></html>"
  end

  @doc """
  The browser's arguments to render `target` to `png_path` (pure, for tests). Options:
  `viewport: {width, height}` (default `{1280, 800}`), `profile`, the throwaway user-data
  directory, and `font_wait_ms`, the wait budget of a page with web fonts (absent: no wait).
  """
  @spec args(Path.t() | String.t(), Path.t(), keyword()) :: [String.t()]
  def args(target, png_path, opts) do
    {width, height} = Keyword.get(opts, :viewport, @viewport)

    [
      "--headless",
      "--disable-gpu",
      "--hide-scrollbars",
      "--no-first-run",
      "--window-size=#{width},#{height}",
      "--user-data-dir=#{Keyword.get(opts, :profile, "")}",
      "--screenshot=#{Path.expand(png_path)}"
    ] ++ font_wait(Keyword.get(opts, :font_wait_ms)) ++ [location(target)]
  end

  defp font_wait(nil), do: []
  defp font_wait(ms), do: ["--virtual-time-budget=#{ms}"]

  defp location("http://" <> _ = url), do: url
  defp location("https://" <> _ = url), do: url

  defp location(path),
    do:
      "file:///" <>
        (path |> Path.expand() |> String.replace("\\", "/") |> String.trim_leading("/"))

  defp render(exe, target, png_path, opts) do
    profile =
      Path.join(System.tmp_dir!(), "factory-capture-#{System.unique_integer([:positive])}")

    _ = File.rm(png_path)
    args = args(target, png_path, Keyword.put(opts, :profile, profile))

    outcome =
      case run(exe, args, Keyword.get(opts, :font_wait_ms), opts) do
        {:ok, _ran} -> check(png_path)
        {:error, reason} -> {:error, {:capture_failed, reason}}
      end

    _ = File.rm_rf(profile)
    outcome
  end

  # One run of the browser: `{:ok, what the runner returned}` or `{:error, reason}`. The wait
  # budget runs inside the session, so the session's limit grows by it.
  defp run(exe, args, budget_ms, opts) do
    timeout_ms = @timeout_ms + (budget_ms || 0)
    runner = Keyword.get(opts, :runner, &run_browser/3)
    task = Task.async(fn -> runner.(exe, args, timeout_ms) end)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, ran} -> {:ok, ran}
      {:exit, reason} -> {:error, reason}
      nil -> {:error, :timeout}
    end
  rescue
    error in ErlangError -> {:error, error.original}
  end

  defp run_browser(exe, args, _timeout_ms), do: System.cmd(exe, args, stderr_to_stdout: true)

  defp check(png_path) do
    case File.stat(png_path) do
      {:ok, %{size: size}} when size > 0 -> {:ok, png_path}
      _ -> {:error, {:capture_failed, :no_image}}
    end
  end
end
