defmodule Factory.Milestone.TerminalScreenTest do
  @moduledoc """
  FAB-705.7: the text a terminal product's `gate:screens` writes becomes ONE `<pre>` page that
  `Factory.Conception.Capture.png/3` renders in the terminal frame of `Factory.Conception.Surface`.
  """

  use ExUnit.Case, async: true

  alias Factory.Conception.Surface
  alias Factory.Milestone.TerminalScreen

  defp body(text), do: text |> TerminalScreen.html() |> elem(0)

  test "markup in the text is escaped" do
    html = body("<b>bold?</b> & \"q\"")
    assert html =~ "&lt;b&gt;bold?&lt;/b&gt; &amp;"
    refute html =~ "<b>"
  end

  test "the 16 colours come from the xterm palette, foreground and background" do
    assert body("\e[31mred\e[0m") =~ ~s(<span style="color:#cd0000">red</span>)
    assert body("\e[94mblue") =~ "color:#5c5cff"
    assert body("\e[42mok") =~ "background:#00cd00"
    assert body("\e[103mhi") =~ "background:#ffff00"
  end

  test "weight, underline and the reset" do
    html = body("\e[1mtitle\e[22m plain \e[4mlink\e[0m end")
    assert html =~ ~s(<span style="font-weight:bold">title</span> plain )
    assert html =~ ~s(<span style="text-decoration:underline">link</span> end)
  end

  test "the 256 colours and the 24-bit colour" do
    assert body("\e[38;5;208mx") =~ "color:#ff8700"
    assert body("\e[38;5;9mx") =~ "color:#ff0000"
    assert body("\e[48;5;244mx") =~ "background:#808080"
    assert body("\e[38;2;10;20;30mx") =~ "color:#0a141e"
    assert body("\e[1;48;2;255;0;128mx") =~ "font-weight:bold;background:#ff0080"
  end

  test "other sequences are dropped: clear screen, hide cursor, a title, a lone escape" do
    html = body("\e[2J\e[H\e[?25lhello\e]0;title\a world\e")
    assert html =~ "<pre>hello world</pre>"
  end

  test "CRLF is one line break" do
    assert body("a\r\nb\r\n") =~ "<pre>a\nb\n</pre>"
  end

  test "the frame is the terminal's, and the height grows with the lines up to 4000 px" do
    {width, 600} = "one line" |> TerminalScreen.html() |> elem(1)
    assert {^width, _} = Surface.frame(:terminal)

    {_, tall} = 1..100 |> Enum.map_join("\n", &"line #{&1}") |> TerminalScreen.html() |> elem(1)
    assert tall > 600 and tall < 4000

    {_, cap} = 1..399 |> Enum.map_join("\n", &"#{&1}") |> TerminalScreen.html() |> elem(1)
    assert cap == 4000
  end

  test "a text over 400 lines or 64 KB is cut, with a last line saying so" do
    html = 1..500 |> Enum.map_join("\n", &"line #{&1}") |> body()
    assert html =~ "line 400\n"
    refute html =~ "line 401"
    assert html =~ "cut by the factory"

    big = body(String.duplicate("é", 40_000))
    assert byte_size(big) < 70_000
    assert big =~ "cut by the factory"
    assert String.valid?(big)
  end
end
