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
end
