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
  """

  @viewport {1280, 800}
  @timeout_ms 60_000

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
    case browser() do
      nil -> {:error, :browser_unavailable}
      exe -> render(exe, target, png_path, opts)
    end
  end

  @doc """
  The browser's arguments to render `target` to `png_path` (pure, for tests). Options:
  `viewport: {width, height}` (default `{1280, 800}`) and `profile`, the throwaway user-data
  directory.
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
      "--screenshot=#{Path.expand(png_path)}",
      location(target)
    ]
  end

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

    task = Task.async(fn -> System.cmd(exe, args, stderr_to_stdout: true) end)

    outcome =
      case Task.yield(task, @timeout_ms) || Task.shutdown(task, :brutal_kill) do
        {:ok, {_output, _code}} -> check(png_path)
        {:exit, reason} -> {:error, {:capture_failed, reason}}
        nil -> {:error, {:capture_failed, :timeout}}
      end

    _ = File.rm_rf(profile)
    outcome
  rescue
    error in ErlangError -> {:error, {:capture_failed, error.original}}
  end

  defp check(png_path) do
    case File.stat(png_path) do
      {:ok, %{size: size}} when size > 0 -> {:ok, png_path}
      _ -> {:error, {:capture_failed, :no_image}}
    end
  end
end
