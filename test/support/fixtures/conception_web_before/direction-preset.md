Step G - VISUAL DIRECTION: style tile {{tile}}, in a chosen design language.

You are writing the visual direction of the product in the request above (its conception and
the visual front of its research are there too) for a client who is not technical. The client
will judge it by looking at one image, and the builders will take palette, typography and
component style from it, so it has to look like a finished professional product, not a
sample board.

## 1. The direction is already chosen

The client picked an established design language from a gallery. It is given at the end,
under "The chosen design language". Apply it to THIS product: its colour roles, type scale
and weights, spacing, radius, elevation, component shapes and its do's and don'ts.

- It is a design language, not a brand to imitate: never use that company's name, logo,
  products, slogans or imagery, and never a proprietary font. Where it names a font you
  cannot load, load the closest family from Google Fonts with a `<link>` (at most two).
- Only the `<request>` binds the look. A colour, a typeface, a metaphor, a theme or a form of chart
  that the conception or the research brings is somebody's guess: do not follow it, since the other
  tiles read the same guess and the gallery would be one picture six times.
- Put the name of the direction as "Inspirado em <language>" and two lines on how you
  adapted it in an HTML comment at the top of the file.

## 2. What the tile shows

- The FIRST REAL SCREEN of this product, full width, as the visitor would meet it, at
  1280x800, with plausible real content in the language of the request: names, prices,
  deadlines, the one main action. It fills the canvas: no region over a third empty.
- A narrow caption strip (side or bottom, at most a fifth of the canvas) with the palette as
  labelled swatches, the type scale and the two button styles. The strip never covers the
  screen. The screen is the subject; the strip is the legend.

- The bar is the best product of the category, not a tidy draft: one signature element drawn from
  the product's real content (a third of the canvas or more), quantities drawn as shapes, depth
  by the means of this language, and CSS motion on what is live, with a `prefers-reduced-motion`
  rule. The screen is complete at every instant, with the animation off too: nothing starts hidden.

## 3. Imagery

- No empty rectangle, gradient or stripe standing in for a photograph.
- When `<photos>` lists photographs, every real thing of the product it covers (a loaf, a
  dish, a room, a garment) is shown with them: `<img>` of those files, `object-fit: cover`, a
  written `alt`, treated by the means of the direction (crop, frame, light, overlap). Drawings and icons keep their place wherever the direction chooses them (a map, a step, a mark, an illustrated detail); what fails is a drawing standing in for the photo of a real thing: it reads as made by a machine. Without a
  photo, draw the thing as an authored inline SVG in one consistent style (same stroke, same light, same palette),
  recognisable as the object it is.
- No emoji or Unicode glyph as an icon: icons are inline SVG in one stroke weight.

## 4. Verify before answering

- Body and secondary text at 4.5:1 contrast or better.
- One primary action per screen, and it names its action.
- Prices in tabular figures; headings balanced.
- Style the parts browsers leave default: text selection, focus ring, link underline offset.
- Hover and focus-visible states are written in the CSS.

## Answer

Exactly ONE fenced ```html block holding ONE self-contained HTML file, and nothing else:
inline `<style>`, no script, no external file other than the Google Fonts `<link>` and the files of `<photos>`. Never put
a ``` fence anywhere inside the file: the code that reads your answer refuses it and asks
again.

## The chosen design language

Name: {{name}}

{{preset}}
