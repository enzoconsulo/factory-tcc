defmodule Factory.InterfaceGate.Contract do
  @moduledoc """
  The colour rule of the interface gate (FAB-404.13), in Elixir and with no tool of its own, so it
  answers on every surface the detector cannot read (Go, Dart, Kotlin, XAML...): a screen uses
  the theme's tokens and does not write a colour. In a screen file that is not one of the visual
  foundation's files (`foundation?/1`, `config :factory, :visual_foundation_globs`), every hex
  colour literal (`#rgb`, `#rgba`, `#rrggbb`, `#rrggbbaa`, `0xRRGGBB`, `0xAARRGGBB`) is a finding
  `colour-literal-outside-theme`, severity `warning`. A comment line and an `.svg` file are not
  read. `Factory.InterfaceGate.check/2` runs it as its `:contract` half, which applies the
  written exceptions and decides what blocks.
  """

  alias Factory.DesignLibrary
  alias Factory.Management.Paths

  @rule "colour-literal-outside-theme"

  # Fallback for `config :factory, :visual_foundation_globs`: where the theme's tokens live. No
  # bare `**/tokens.*`: an `src/auth/tokens.ts` would take the foundation's place (R-U9).
  @default_foundation_globs ~w(**/tokens/** tokens/** **/tailwind* tailwind* **/theme* **/*.css
                               **/layout* **/components/ui/** **/styles* **/colors*
                               **/palette* **/typography* **/theme/** **/themes/**
                               **/ui/tokens.* **/tui/tokens.* **/styles/tokens.*
                               **/design/tokens.*)

  # Not after a word character or `&` (an HTML entity `&#1234;`), not before one: `#12345`, a
  # `#define` or `0x1F` is not a colour.
  @literal ~r/(?<![\w&])#(?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6}|[0-9a-fA-F]{3,4})(?!\w)|(?<!\w)0[xX](?:[0-9a-fA-F]{8}|[0-9a-fA-F]{6})(?!\w)/
  # A line that is a comment in the screen languages: `//`, `/*`, `*`, `<!--`, `{/*`, `--`, and
  # `#` followed by a space (Python, Ruby, Elixir), never `#fff` itself.
  @comment ~r{\A\s*(?://|/\*|\*(?:\s|/|\z)|<!--|\{/\*|--\s|#(?:\s|!|\z))}

  @doc """
  The font families of the project's `_management/DESIGN.md` header: the first name of each
  `typography.<level>.fontFamily`, without quotes or fallbacks, unique. `[]` without the file, a
  readable header or `typography` (FAB-404.14, rule `font-outside-contract` of the page).
  """
  @spec fonts(Path.t()) :: [String.t()]
  def fonts(root) do
    with {:ok, text} <- File.read(Path.join(root, Paths.design())),
         {:ok, %{"typography" => %{} = typography}} <- DesignLibrary.parse_header(text) do
      for {_level, %{"fontFamily" => family}} <- typography,
          is_binary(family),
          name =
            family
            |> String.split(",")
            |> hd()
            |> String.trim()
            |> String.replace(~r/\A["']|["']\z/, ""),
          name != "",
          uniq: true,
          do: name
    else
      _ -> []
    end
  end

  @doc "The rule id of the findings."
  @spec rule() :: String.t()
  def rule, do: @rule

  @doc "The hex colour literals of one source `line`, none when the line is a comment."
  @spec literals(String.t()) :: [String.t()]
  def literals(line) do
    if Regex.match?(@comment, line),
      do: [],
      else: @literal |> Regex.scan(line) |> List.flatten()
  end

  @doc """
  The findings of `paths` (relative to `root`): every hex colour literal of a file that is not of
  the visual foundation nor an `.svg`. An unreadable file has none.
  """
  @spec findings(Path.t(), [String.t()]) :: [map()]
  def findings(root, paths) do
    for path <- paths,
        not foundation?(path),
        String.downcase(Path.extname(path)) != ".svg",
        {:ok, text} <- [File.read(Path.join(root, path))],
        {line, number} <- text |> String.split(~r/\r?\n/) |> Enum.with_index(1),
        literal <- literals(line) do
      %{rule: @rule, severity: "warning", file: path, line: number, detail: literal}
    end
  end

  @doc """
  Whether `path` is one of the visual foundation's files (`:visual_foundation_globs`): where
  the theme lives, so where a colour may be written. The same globs choose the foundation task
  (`Factory.Queue.Worker.Plan`).
  """
  @spec foundation?(String.t()) :: boolean()
  def foundation?(path) do
    globs = Application.get_env(:factory, :visual_foundation_globs, @default_foundation_globs)
    Enum.any?(globs, &Regex.match?(glob_regex(&1), path))
  end

  # `**/` is zero or more folders, a trailing `**` anything below, `*` anything inside one name.
  # In any case: `Theme.kt` and `Colors.cs` are the theme of their stacks (FAB-707.37).
  defp glob_regex(glob) do
    body =
      glob
      |> Regex.escape()
      |> String.replace("\\*\\*/", "(?:.*/)?")
      |> String.replace("\\*\\*", ".*")
      |> String.replace("\\*", "[^/]*")

    Regex.compile!("\\A#{body}\\z", "i")
  end
end
