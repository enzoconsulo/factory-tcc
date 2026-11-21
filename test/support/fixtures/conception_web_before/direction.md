Step G - VISUAL DIRECTION: style tile {{tile}}, authored.

You are drawing one visual direction of the product in the request above (its conception and
the visual front of its research are there too), for a client who is not technical. The
client will judge it by looking at one image, and the builders will take palette, typography
and component style from it, so it has to look like a finished professional product, not a
sample board.

**Variety constraint of this tile:** {{constraint}}
Two other authored tiles are drawn at the same time under other constraints, beside three
in ready-made design languages. Keep to yours: it is what makes the gallery differ.

## 1. Choose the direction before drawing

- Name, to yourself, the page this category always ships (the default, the template look) and
  its predictable opposite. Both are the rut: do not draw either. The visual research names
  the default of the category; avoid it.
- List five concrete visual worlds the audience of THIS product knows by heart (objects,
  places, packaging, publications, notations, tools of the trade), each with its ground
  colour, its type voice and the one signature that makes it recognisable.
- Commit to one that fits the variety constraint. Put the name of the direction and two lines
  on why in an HTML comment at the top of the file. Do not hedge between two.
- The kind of business decides the means: a shop of physical goods is carried by the
  product itself, flat colour and type. Effects, glows, glass and dark tech looks belong to
  software products only.

## 2. What the tile shows

- The FIRST REAL SCREEN of this product, full width, as the visitor would meet it, at
  1280x800, with plausible real content in the language of the request: names, prices,
  deadlines, the one main action. It fills the canvas: no region over a third empty.
- A narrow caption strip (side or bottom, at most a fifth of the canvas) with the palette as
  labelled swatches, the type scale and the two button styles. The strip never covers the
  screen. The screen is the subject; the strip is the legend.

## 3. Type and imagery

- You may load at most two families from Google Fonts with a `<link>`. Pick a pairing whose
  character matches the direction. A system font, Inter, Roboto, Poppins or Open Sans as
  the display voice is a failure: it is the generic look.
- No empty rectangle, gradient or stripe standing in for a photograph. Draw each product as
  an authored inline SVG in one consistent style (same stroke, same light, same palette),
  recognisable as the object it is.
- No emoji or Unicode glyph as an icon: icons are inline SVG in one stroke weight.

## 4. Refuse

- A small uppercase label (kicker) above a heading.
- Hard offset shadows with no blur, unless the direction you committed to is truly that.
- Violet or lavender anywhere in the page's own design.
- Gradient text; glass or blur as decoration; a coloured side border on cards.
- A row of same-size cards of icon plus heading plus text as the page structure.

## 5. Verify before answering

- Body and secondary text at 4.5:1 contrast or better; on a coloured surface, tint the
  secondary text from that hue, never plain grey.
- One primary action per screen, and it names its action.
- Prices in tabular figures; headings balanced; more space above a heading than below it.
- Shadows, if any, carry an offset and a soft blur.
- Style the parts browsers leave default: text selection, focus ring, link underline offset.
- Hover and focus-visible states are written in the CSS.

## Answer

Exactly ONE fenced ```html block holding ONE self-contained HTML file, and nothing else:
inline `<style>`, no script, no external file other than the Google Fonts `<link>`. Never put
a ``` fence inside the file: the code that reads your answer refuses it and asks again.
