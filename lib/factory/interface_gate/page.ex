defmodule Factory.InterfaceGate.Page do
  @moduledoc """
  The rendered-page check of the interface gate (FAB-404.10): `priv/interface_gate/check.mjs`,
  run by `node` through `Factory.Tools.Command`, opens each page in the Edge/Chrome the capture
  already uses (`Factory.Conception.Capture.browser/0`) at 1280x800 and 390x844 and measures
  `overflow-x`, `overlap` and `empty-area` (the rules are in the script's header and in
  `priv/interface_gate/rules.md`).

  The defect it exists for is one no static detector sees: on 16/11, in `checkout-sonnet.html`
  at 390 px, the main button covered the order summary. Only the page laid out at that width
  shows it.

  No `node`, no browser, a browser that does not start or a page that does not load is
  `unavailable`, never a failure.
  """

  alias Factory.Conception.Capture
  alias Factory.Tools.Command

  @viewports ["1280x800", "390x844"]
  @width_height 900
  @timeout_ms 90_000
  @tail_chars 600

  @doc "The viewports every page is measured at."
  @spec viewports() :: [String.t()]
  def viewports, do: @viewports

  @doc """
  Checks `pages` (local files or `http(s)://` URLs) inside `root`. Options: `:browser` (default
  `Capture.browser/0`), `:node` (default `"node"`), `:timeout` (ms, default 90 000) and
  `:fonts` (the DESIGN.md families: turns on `font-outside-contract`), `:widths` (viewport widths at a height of 900 px, in place of `viewports/0`). Each
  finding carries the page in `file` (line 0) and the viewport at the head of `detail`.
  """
  @spec run([String.t()], Path.t(), keyword()) ::
          {:ok, [map()], [String.t()]} | {:unavailable, String.t()}
  def run([], _root, _opts), do: {:ok, [], []}

  def run(pages, root, opts) do
    case Keyword.get_lazy(opts, :browser, &Capture.browser/0) do
      nil -> {:unavailable, "the rendered page was not checked: no Edge or Chrome browser"}
      browser -> measure(pages, root, browser, opts)
    end
  end

  defp measure(pages, root, browser, opts) do
    timeout = Keyword.get(opts, :timeout, @timeout_ms)
    viewports = opts |> viewports() |> Enum.flat_map(&["--viewport", &1])
    fonts = if opts[:fonts] in [nil, []], do: [], else: ["--fonts", Enum.join(opts[:fonts], "|")]
    args = [script(), "--browser", browser, "--timeout", to_string(timeout)] ++ viewports ++ fonts

    # The script has its own deadline; the command's is a margin over it for the browser's exit.
    case Command.run(root, Keyword.get(opts, :node, "node"), args ++ pages,
           timeout: timeout + 15_000
         ) do
      {:ok, %{reason: :normal, code: code, stdout: output}} when code in [0, 3] ->
        read(output)

      {:ok, %{reason: :timeout}} ->
        {:unavailable, "the rendered page ran past its #{timeout} ms"}

      {:ok, %{code: code, stdout: output, stderr: errors}} ->
        {:unavailable, "the rendered-page check exited with #{code}: #{tail(output <> errors)}"}

      {:error, {:executable_missing, name}} ->
        {:unavailable, "the rendered page was not checked: `#{name}` (node) is not installed"}

      {:error, reason} ->
        {:unavailable, "the rendered page was not checked: #{inspect(reason)}"}
    end
  end

  defp viewports(opts) do
    case Keyword.get(opts, :widths) do
      nil -> @viewports
      widths -> Enum.map(widths, &"#{&1}x#{@width_height}")
    end
  end

  defp script, do: Application.app_dir(:factory, "priv/interface_gate/check.mjs")

  # The script prints ONE json object, on its last line.
  defp read(output) do
    line = output |> String.trim() |> String.split("\n") |> List.last()

    case Jason.decode(line || "") do
      {:ok, %{"findings" => findings, "unavailable" => unavailable}}
      when is_list(findings) and is_list(unavailable) ->
        {:ok, Enum.map(findings, &finding/1), Enum.map(unavailable, &to_string/1)}

      _ ->
        {:unavailable, "the rendered-page check's output is unreadable: #{tail(output)}"}
    end
  end

  defp finding(raw) do
    %{
      rule: to_string(raw["rule"]),
      severity: to_string(raw["severity"]),
      file: to_string(raw["target"]),
      line: 0,
      detail: "at #{raw["viewport"]}: #{raw["detail"]}"
    }
  end

  defp tail(text) do
    text = String.trim(text)

    if String.length(text) <= @tail_chars,
      do: text,
      else: "..." <> String.slice(text, -@tail_chars, @tail_chars)
  end
end
