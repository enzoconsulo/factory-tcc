defmodule Factory.Conception.Surface do
  @moduledoc """
  What step G draws on each surface of the product (FAB-407.24), as ONE table: the screen the
  tile shows, the frame it is captured in, the widths the interface gate opens it at, how many
  ready-made styles join the authored tiles, and the variety constraints of the authored ones.

  The surface is the roadmap's (`Factory.Conception.Roadmap.surface/1`, FAB-407.23); `:none`
  draws nothing and has no row. The `web` row is the gallery as it was before the surface: the
  same screen sentence, the same 1280x800 frame, the same gate widths and the same three
  constraints, word for word. The doctrines get their pieces through `values/1`.
  """

  @typedoc "A surface with a screen to draw."
  @type t :: :web | :mobile | :desktop | :terminal

  # `screen`, `legend` and `siblings` are cut into the doctrines in place of the web text they replaced,
  # so the web values keep that text's line breaks and indentation.
  @beside_presets "Two other authored tiles are drawn at the same time under other constraints, " <>
                    "beside three\nin ready-made design languages."

  @rows %{
    web: %{
      screen:
        "The FIRST REAL SCREEN of this product, full width, as the visitor would meet it, at\n" <>
          "  1280x800",
      legend: "the palette as\n  labelled swatches, the type scale and the two button styles",
      frame: {1280, 800},
      widths: [1280, 390],
      presets: 3,
      siblings: @beside_presets,
      constraints: [
        "Ground: white or near-white and cool. Heading voice: a serif.",
        "Ground: a saturated or deep colour. Heading voice: a grotesque sans-serif.",
        "Free: the ground and the heading voice are yours to choose."
      ]
    },
    mobile: %{
      screen:
        "The FIRST REAL SCREEN of this app, on the phone, filling the whole 390x844 frame (no\n" <>
          "  device frame drawn): the status bar, the app's own navigation, touch-sized targets",
      legend: "the palette as\n  labelled swatches, the type scale and the two button styles",
      frame: {390, 844},
      widths: [390],
      presets: 3,
      siblings: @beside_presets,
      constraints: [
        "Ground: light, the content on full-bleed lists or cards. Heading voice: a humanist sans-serif.",
        "Ground: a dark or deep colour. Heading voice: a condensed or geometric sans-serif.",
        "Free: the ground and the heading voice are yours to choose."
      ]
    },
    desktop: %{
      screen:
        "The MAIN WINDOW of this application, filling the whole 1280x800 frame: its title bar,\n" <>
          "  its menu or sidebar and a dense work area",
      legend: "the palette as\n  labelled swatches, the type scale and the two button styles",
      frame: {1280, 800},
      widths: [1280, 1024],
      presets: 3,
      siblings: @beside_presets,
      constraints: [
        "Ground: a light neutral window with a tinted sidebar. Heading voice: a serif.",
        "Ground: a dark work area with one saturated accent. Heading voice: a grotesque sans-serif.",
        "Free: the ground and the heading voice are yours to choose."
      ]
    },
    terminal: %{
      screen:
        "The MAIN SCREEN of this program in a terminal, filling the whole 1000x600 frame: ONE\n" <>
          "  `<pre>` holding a grid of 100 columns by 30 lines, in ONE monospaced font, with at most\n" <>
          "  the 16 ANSI colours plus the ground and the text colour",
      legend:
        "the colour roles\n  (which ANSI colour plays which part), the glyphs (borders, bullets, " <>
          "status marks) and the\n  spacing",
      frame: {1000, 600},
      widths: [1000],
      presets: 0,
      siblings: "Five other authored tiles are drawn at the same time under other constraints.",
      constraints: [
        "Ground: the terminal's dark default. Voice: monochrome text with ONE accent colour.",
        "Ground: dark. Voice: panels framed in box-drawing lines, a title in each frame.",
        "Ground: light, dark text on a pale ground. Voice: running text with no frame at all.",
        "Ground: dark under a full-width coloured status bar. Voice: a dense aligned table.",
        "Ground: dark. Voice: blocks of inverse video marking the sections of the screen.",
        "Free: the ground and the voice are yours to choose."
      ]
    }
  }

  @doc "The sentence of the screen the tile shows (it names the frame)."
  @spec screen(t()) :: String.t()
  def screen(surface), do: row(surface).screen

  @doc "The `{width, height}` the tiles and the final screen are captured in."
  @spec frame(t()) :: {pos_integer(), pos_integer()}
  def frame(surface), do: row(surface).frame

  @doc "The widths the interface gate opens the tile at."
  @spec widths(t()) :: [pos_integer()]
  def widths(surface), do: row(surface).widths

  @doc "How many ready-made styles of the library join the authored tiles (none in a terminal)."
  @spec presets(t()) :: non_neg_integer()
  def presets(surface), do: row(surface).presets

  @doc "The variety constraint of each authored tile, in tile order."
  @spec constraints(t()) :: [String.t()]
  def constraints(surface), do: row(surface).constraints

  @doc """
  The options of `Factory.InterfaceGate.check/2` for the surface: its widths and, in a
  terminal, only the rendered-page half (the source detector reads web CSS).
  """
  @spec gate_opts(t()) :: keyword()
  def gate_opts(:terminal), do: [widths: widths(:terminal), detector: false]
  def gate_opts(surface), do: [widths: widths(surface)]

  @doc """
  The rule the author learns before drawing (FAB-407.24, item 6): the widths the gate opens the
  screen at, and no fixed width above the smallest of them.
  """
  @spec fit(t()) :: String.t()
  def fit(surface) do
    widths = widths(surface)

    "The interface gate opens this screen at #{Enum.join(widths, " and ")} px wide: nothing in " <>
      "it may have a fixed width over #{Enum.min(widths)} px, so the layout holds at each of " <>
      "those widths."
  end

  @doc "The doctrine markers of the surface, as `template/2` replaces them."
  @spec values(t()) :: [{String.t(), String.t()}]
  def values(surface) do
    {width, height} = frame(surface)

    [
      {"screen", screen(surface)},
      {"legend", row(surface).legend},
      {"siblings", row(surface).siblings},
      {"fit", fit(surface)},
      {"frame", "#{width}x#{height}"},
      {"surface", Atom.to_string(surface)}
    ]
  end

  defp row(surface), do: Map.fetch!(@rows, surface)
end
