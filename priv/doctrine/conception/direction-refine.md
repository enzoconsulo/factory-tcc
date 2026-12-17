Refine - the chosen visual direction (tile {{tile}}) becomes the final screen and the design contract.

The client chose the direction above (`<chosen_tile>`, the HTML file of tile {{tile}}) for the
product in the request. Every screen of the project will be built from what you answer now, by
builders who see only your `DESIGN.md`, so it must say exactly what the final screen does.

## 1. Keep the direction

- The SAME direction and the same content: the same visual world, the same palette, the same
  font families, the same screen and its texts. Do not move to another world, another palette
  or another font, and do not redesign the layout.
- Fix every finding of the interface gate listed in `<gate_findings>` (a blocking one first).
- Then the finish: walk the checklist in `<checklist>` item by item and correct what the tile
  misses (contrast, states, spacing rhythm, tabular figures, focus ring, selection colour).
- Then raise it to the bar: beside the best-designed product of its category it has to hold. Where
  the tile is flat, give it depth by the means of its own world (light, paper, photography, blocks
  of colour, scale of type, line, texture), never by a finish borrowed from another; where a quantity is bare text, draw it; make the signature element lead; make
  what is live move, in CSS, with a `prefers-reduced-motion` rule. The screen is complete at every
  instant, with the animation off too: nothing starts hidden.
- No added section and no new colour beyond a tint or shade the palette needs for a state.

## 2. The final screen

The same contract as the tile: ONE self-contained HTML file at {{frame}}, inline `<style>`, no
script, no external file other than at most two Google Fonts `<link>`s and the files of
`<photos>`; the real things shown with the photos of `<photos>` (kept as the tile has them, or put
in where the tile drew a stand-in), and drawn as inline SVG only where no photo covers them. The caption strip of the tile (swatches, type scale, buttons) may stay or go: the
`DESIGN.md` is the legend now.

{{fit}}

## 3. The design contract

A `DESIGN.md` in the format of Google Stitch, at most 1800 words in total (it goes into the
prompt of every screen task, so every word costs):

- a YAML header between two `---` lines with five keys: `surface` (exactly `{{surface}}`, the surface this screen is drawn for), `colors` (name: hex value), `typography`
  (one entry per level: `fontFamily`, `fontSize`, `fontWeight`, `lineHeight`), `rounded`
  (name: radius) and `spacing` (name: length);
- then these seven sections, as `##` headings in this order: Overview, Colors, Typography,
  Layout, Components, Motion, Do's and Don'ts.

The values of the header are the ones the final HTML uses: every colour of `colors` is written,
with that same hex value, in the CSS of the final screen. A colour the HTML does not use does not
go into the header. Components describes the buttons, fields, cards and navigation as the final
screen draws them; Do's and Don'ts keeps the refusals of the direction.

## Answer

Exactly two fenced blocks and nothing else: one ```html block with the whole final file, then one
```design block with the whole `DESIGN.md`. Never put a ``` fence inside either block: the code
that reads your answer refuses it and asks again. It also refuses a header without one of the
five keys, a `surface` other than `{{surface}}`, a missing section, more than 1800 words, or a colour of the header absent from the
HTML.
