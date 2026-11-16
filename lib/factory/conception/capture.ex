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
  page asks for, before the screenshot. Without network the capture does not fail: the fonts
  host is probed first, the PNG comes out with the fallback font and the note
  `:font_fallback` says so.
  """

  @viewport {1280, 800}
  @timeout_ms 60_000
  @font_wait_ms 8_000
  @font_hosts ["fonts.googleapis.com", "fonts.gstatic.com"]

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
  `[:font_fallback]` (the page links web fonts and the fonts host is unreachable). A local
  page that links Google Fonts gets the wait budget `:font_wait_ms` (default #{@font_wait_ms}).

  Options for tests: `:browser` (the executable, skipping the lookup), `:runner` (a function
  `(exe, args, timeout_ms)` running the browser) and `:online?` (a zero-arity function).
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
      online? = Keyword.get(opts, :online?, &fonts_reachable?/0)
      notes = if online?.(), do: [], else: [:font_fallback]
      budget = Keyword.get(opts, :font_wait_ms, @font_wait_ms)

      with {:ok, png} <- render(exe, target, png_path, Keyword.put(opts, :font_wait_ms, budget)),
           do: {:ok, png, notes}
    else
      with {:ok, png} <- render(exe, target, png_path, Keyword.delete(opts, :font_wait_ms)),
           do: {:ok, png, []}
    end
  end

  defp fonts_reachable? do
    case :gen_tcp.connect(~c"fonts.gstatic.com", 443, [:binary, active: false], 3_000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, _reason} ->
        false
    end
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

    # The wait budget runs inside the session: the session's limit grows by it.
    timeout_ms = @timeout_ms + Keyword.get(opts, :font_wait_ms, 0)
    runner = Keyword.get(opts, :runner, &run_browser/3)
    task = Task.async(fn -> runner.(exe, args, timeout_ms) end)

    outcome =
      case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, _ran} -> check(png_path)
        {:exit, reason} -> {:error, {:capture_failed, reason}}
        nil -> {:error, {:capture_failed, :timeout}}
      end

    _ = File.rm_rf(profile)
    outcome
  rescue
    error in ErlangError -> {:error, {:capture_failed, error.original}}
  end

  defp run_browser(exe, args, _timeout_ms), do: System.cmd(exe, args, stderr_to_stdout: true)

  defp check(png_path) do
    case File.stat(png_path) do
      {:ok, %{size: size}} when size > 0 -> {:ok, png_path}
      _ -> {:error, {:capture_failed, :no_image}}
    end
  end
end
