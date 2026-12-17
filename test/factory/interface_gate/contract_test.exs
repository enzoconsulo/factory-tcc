defmodule Factory.InterfaceGate.ContractTest do
  @moduledoc """
  The colour rule of the interface gate (`Factory.InterfaceGate.Contract`, FAB-404.13): a hex
  colour written in a screen file outside the theme files is a finding, in any language.
  """

  use ExUnit.Case, async: true

  alias Factory.InterfaceGate.Contract

  setup do
    dir = Path.join(System.tmp_dir!(), "contract-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  defp write!(dir, path, text) do
    File.mkdir_p!(Path.dirname(Path.join(dir, path)))
    File.write!(Path.join(dir, path), text)
  end

  test "fonts/1: the first name of each fontFamily, unique", %{dir: dir} do
    write!(dir, "_management/DESIGN.md", """
    ---
    name: X
    typography:
      h1:
        fontFamily: "'Alegreya Sans', sans-serif"
      body:
        fontFamily: Source Sans 3
      small:
        fontFamily: "Source Sans 3"
    ---
    # X
    """)

    assert dir |> Contract.fonts() |> Enum.sort() == ["Alegreya Sans", "Source Sans 3"]
  end

  test "fonts/1: no file, unreadable header or no typography is []", %{dir: dir} do
    assert Contract.fonts(dir) == []
    write!(dir, "_management/DESIGN.md", "no header
")
    assert Contract.fonts(dir) == []
    write!(dir, "_management/DESIGN.md", "---
name: X
---
# X
")
    assert Contract.fonts(dir) == []
  end

  @table [
    {"  color: '#0E4A47',", ["#0E4A47"]},
    {"    return Color(0xFF0E4A47);", ["0xFF0E4A47"]},
    {~s|	style := lipgloss.NewStyle().Foreground(lipgloss.Color("#fff"))|, ["#fff"]},
    {~s|<TextBlock Foreground="#FF0E4A47" Text="x"/>|, ["#FF0E4A47"]},
    {"const c = 0x0E4A47;", ["0x0E4A47"]},
    {"  // #0E4A47", []},
    {"# 0E4A47 heading", []},
    {"  // see issue #1234", []},
    {"  /* #0E4A47 */", []},
    {"# the brand is #0E4A47", []},
    {"const mask = 0x1F;", []},
    {"<a href=\"#top\">&#1234;</a>", []},
    {"const n = 12345; const id = \"#12345\";", []}
  ]

  test "a line answers its hex colours, and a comment line or a short integer answers none" do
    for {line, expected} <- @table do
      assert Contract.literals(line) == expected, "#{inspect(line)}"
    end
  end

  test "findings carry the rule, file:line and the literal; markdown and svg are not read",
       %{dir: dir} do
    write!(dir, "internal/ui/list.go", "package ui\n\nvar title = \"#fff\"\n")
    write!(dir, "assets/logo.svg", "<svg fill=\"#0E4A47\"/>")

    assert [finding] = Contract.findings(dir, ["internal/ui/list.go", "assets/logo.svg"])

    assert finding == %{
             rule: "colour-literal-outside-theme",
             severity: "warning",
             file: "internal/ui/list.go",
             line: 3,
             detail: "#fff"
           }
  end

  test "the same literal in a theme file of the visual foundation is no finding", %{dir: dir} do
    write!(dir, "src/theme/colors.ts", "export const brand = '#0E4A47';\n")
    write!(dir, "src/App.tsx", "const c = '#0E4A47';\n")

    assert Contract.foundation?("src/theme/colors.ts")

    assert [%{file: "src/App.tsx"}] =
             Contract.findings(dir, ["src/theme/colors.ts", "src/App.tsx"])
  end

  # R-U9: inside a theme folder, and a tokens file of a screen folder, is the theme; a tokens file
  # anywhere else (`src/auth/tokens.ts`) is not, or it would take the foundation's place.
  test "a theme folder and a screen folder's tokens file are the foundation; auth tokens are not" do
    for path <- ~w(src/theme/tokens.ts src/theme/paperTheme.ts readlist/tui/tokens.py
                   app/themes/dark.ts readlist/tui/theme.tcss src/tokens/colors.ts),
        do: assert(Contract.foundation?(path), path)

    for path <- ~w(src/auth/tokens.ts lib/thematic.ex),
        do: refute(Contract.foundation?(path), path)
  end

  test "a literal in the terminal theme's tokens file is no finding", %{dir: dir} do
    write!(dir, "readlist/tui/tokens.py", "ACCENT = \"#0E4A47\"
")
    write!(dir, "readlist/tui/list.py", "c = \"#0E4A47\"
")

    assert [%{file: "readlist/tui/list.py"}] =
             Contract.findings(dir, ["readlist/tui/tokens.py", "readlist/tui/list.py"])
  end
end
