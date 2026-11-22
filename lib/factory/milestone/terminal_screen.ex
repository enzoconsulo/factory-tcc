defmodule Factory.Milestone.TerminalScreen do
  @moduledoc """
  The text a terminal product's `gate:screens` writes (`<name>.txt`, with its colour sequences),
  turned into ONE html page of a monospaced `<pre>` that `Factory.Conception.Capture.png/3`
  renders for the milestone review (FAB-705.7). Pure: no file, no browser.

  It reads the text (HTML-escaped), weight, underline and inverse, the 16 colours (the xterm
  palette, fixed below), the 256 and the 24-bit colour, foreground and background. Any other
  sequence (cursor, clear screen, a window title) is dropped, and CRLF is one line break. A text
  over 64 KB or 400 lines is cut, with a last line saying so. The page is as wide as the
  terminal frame of `Factory.Conception.Surface` and as tall as its lines, from the frame's
  height up to 4000 px.
  """

  alias Factory.Conception.Surface

  @max_bytes 64 * 1024
  @max_lines 400
  @max_height 4000
  @line_px 20
  @padding_px 10
  @cut_line "[cut by the factory: the screen had more than #{@max_lines} lines or 64 KB]"

  # The xterm default 16 colours.
  @palette {"#000000", "#cd0000", "#00cd00", "#cdcd00", "#0000ee", "#cd00cd", "#00cdcd",
            "#e5e5e5", "#7f7f7f", "#ff0000", "#00ff00", "#ffff00", "#5c5cff", "#ff00ff",
            "#00ffff", "#ffffff"}
  @ground "#000000"
  @ink "#e5e5e5"
  @cube [0, 95, 135, 175, 215, 255]

  # A CSI sequence, an OSC one (ended by BEL or ST, or by the end of the text), any other escape.
  @sequence ~r/\e\[[\x30-\x3f]*[\x20-\x2f]*[\x40-\x7e]|\e\][^\a\e]*(?:\a|\e\\)?|\e[^\[\]]?/

  @plain %{fg: nil, bg: nil, bold: false, underline: false, inverse: false}

  @doc "The html page of `text` and the viewport it is rendered at, `{width, height}`."
  @spec html(String.t()) :: {String.t(), {pos_integer(), pos_integer()}}
  def html(text) do
    lines = text |> String.replace("\r\n", "\n") |> String.replace("\r", "") |> cut()
    {width, frame_height} = Surface.frame(:terminal)
    count = length(String.split(lines, "\n"))
    height = (count * @line_px + 2 * @padding_px) |> max(frame_height) |> min(@max_height)
    {page(body(lines)), {width, height}}
  end

  defp cut(text) do
    lines = String.split(text, "\n")

    if byte_size(text) > @max_bytes or length(lines) > @max_lines do
      kept = lines |> Enum.take(@max_lines) |> Enum.join("\n") |> valid_prefix(@max_bytes)
      kept <> "\n" <> @cut_line
    else
      text
    end
  end

  # At most `bytes` bytes, never ending in half a character.
  defp valid_prefix(text, bytes) when byte_size(text) <= bytes, do: text

  defp valid_prefix(text, bytes) do
    case :unicode.characters_to_binary(binary_part(text, 0, bytes)) do
      {_incomplete_or_error, valid, _rest} -> valid
      valid -> valid
    end
  end

  defp body(text) do
    @sequence
    |> Regex.split(text, include_captures: true)
    |> Enum.reduce({@plain, []}, fn
      "\e" <> _ = sequence, {style, out} -> {apply_sequence(sequence, style), out}
      "", acc -> acc
      chunk, {style, out} -> {style, [span(chunk, style) | out]}
    end)
    |> elem(1)
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  defp apply_sequence("\e[" <> rest, style) do
    case String.split_at(rest, -1) do
      {params, "m"} -> sgr(codes(params), style)
      _other -> style
    end
  end

  defp apply_sequence(_other, style), do: style

  defp codes(""), do: [0]

  defp codes(params) do
    params
    |> String.split(";")
    |> Enum.map(fn code ->
      case Integer.parse(code) do
        {n, ""} -> n
        _ -> -1
      end
    end)
  end

  defp sgr([], style), do: style
  defp sgr([0 | rest], _style), do: sgr(rest, @plain)
  defp sgr([1 | rest], style), do: sgr(rest, %{style | bold: true})
  defp sgr([22 | rest], style), do: sgr(rest, %{style | bold: false})
  defp sgr([4 | rest], style), do: sgr(rest, %{style | underline: true})
  defp sgr([24 | rest], style), do: sgr(rest, %{style | underline: false})
  defp sgr([7 | rest], style), do: sgr(rest, %{style | inverse: true})
  defp sgr([27 | rest], style), do: sgr(rest, %{style | inverse: false})
  defp sgr([39 | rest], style), do: sgr(rest, %{style | fg: nil})
  defp sgr([49 | rest], style), do: sgr(rest, %{style | bg: nil})
  defp sgr([38, 5, n | rest], style), do: sgr(rest, %{style | fg: colour_256(n)})
  defp sgr([48, 5, n | rest], style), do: sgr(rest, %{style | bg: colour_256(n)})
  defp sgr([38, 2, r, g, b | rest], style), do: sgr(rest, %{style | fg: rgb(r, g, b)})
  defp sgr([48, 2, r, g, b | rest], style), do: sgr(rest, %{style | bg: rgb(r, g, b)})
  defp sgr([n | rest], style) when n in 30..37, do: sgr(rest, %{style | fg: colour_256(n - 30)})
  defp sgr([n | rest], style) when n in 40..47, do: sgr(rest, %{style | bg: colour_256(n - 40)})
  defp sgr([n | rest], style) when n in 90..97, do: sgr(rest, %{style | fg: colour_256(n - 82)})

  defp sgr([n | rest], style) when n in 100..107,
    do: sgr(rest, %{style | bg: colour_256(n - 92)})

  defp sgr([_unknown | rest], style), do: sgr(rest, style)

  defp colour_256(n) when n in 0..15, do: elem(@palette, n)

  defp colour_256(n) when n in 16..231 do
    i = n - 16
    rgb(Enum.at(@cube, div(i, 36)), Enum.at(@cube, rem(div(i, 6), 6)), Enum.at(@cube, rem(i, 6)))
  end

  defp colour_256(n) when n in 232..255,
    do: rgb(8 + 10 * (n - 232), 8 + 10 * (n - 232), 8 + 10 * (n - 232))

  defp colour_256(_out_of_range), do: nil

  defp rgb(r, g, b) when r in 0..255 and g in 0..255 and b in 0..255,
    do:
      "#" <>
        Enum.map_join(
          [r, g, b],
          &(&1 |> Integer.to_string(16) |> String.pad_leading(2, "0") |> String.downcase())
        )

  defp rgb(_r, _g, _b), do: nil

  defp span(chunk, style) do
    escaped = chunk |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

    case css(style) do
      "" -> escaped
      css -> ["<span style=\"", css, "\">", escaped, "</span>"]
    end
  end

  defp css(style) do
    {fg, bg} =
      if style.inverse, do: {style.bg || @ground, style.fg || @ink}, else: {style.fg, style.bg}

    [
      style.bold && "font-weight:bold",
      style.underline && "text-decoration:underline",
      fg && "color:" <> fg,
      bg && "background:" <> bg
    ]
    |> Enum.filter(& &1)
    |> Enum.join(";")
  end

  defp page(pre) do
    """
    <!doctype html>
    <html><head><meta charset="utf-8"><style>
    html, body { margin: 0; background: #{@ground}; }
    pre { margin: 0; padding: #{@padding_px}px; color: #{@ink}; white-space: pre;
          font: 16px/#{@line_px}px Consolas, "DejaVu Sans Mono", "Courier New", monospace; }
    </style></head><body><pre>#{pre}</pre></body></html>
    """
  end
end
