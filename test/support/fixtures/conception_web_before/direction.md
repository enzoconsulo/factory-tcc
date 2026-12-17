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
- Only the `<request>` binds the look. A colour, a typeface, a metaphor, a theme or a form of chart
  that the conception or the research brings is somebody's guess: do not follow it, since the other
  tiles read the same guess and the gallery would be one picture six times.
- `<already_used>`, when the context has it, lists the styles of the last products made here. This
  one is another product: no ground, type pairing or signature of that list comes back, unless the
  request asks for the same brand.
- Commit to one that fits the variety constraint. Put the name of the direction and two lines
  on why in an HTML comment at the top of the file. Do not hedge between two.
- The kind of business decides the means: a shop of physical goods is carried by the
  product itself; a tool is carried by its own live data; a service by its people and proof.
- The world lends type, palette, density and ONE signature move. It never replaces the layout a
  person expects from this kind of product, nor its controls: a tool dressed as an old machine is
  a costume.

**The bar.** Put the tile beside the best-designed product of its category today: it has to hold.
Tidy, inert and correct is the failure this step exists to avoid. The bar is the same for every
product; the MEANS come from the world you chose, so two products never look alike:

- **One signature**: the biggest thing on the screen, drawn from the product's real content (a
  photograph or an object, a route, a board, a score, a page of type, a chart), a third of the
  canvas or more. It belongs to this subject: moved to another product it would make no sense.
- **Depth by the means of that world**: light, layers of paper, photography, blocks of colour,
  scale of type, line, texture, overlap. A soft glow on a dark ground is one means among these,
  and the one everybody already uses: take it only when the world is truly made of light.
- **Data drawn**: a quantity becomes a shape of that world (a gauge, a stack, a ruler, a tally, an
  area), and a process becomes a path. Text rows are for detail.
- **Colour that means something**: a committed ground and few hues, each with one job.
- **Motion in CSS**: what is live moves the way that world moves (a needle swings, a page turns,
  a point travels), controls answer hover and press, and one short entrance. The screen is complete at every instant, with the
  animation off too, since the client also sees a still image: nothing starts hidden. A
  `prefers-reduced-motion` rule turns it all off.
- In a terminal the same bar is met by the grid, the colour roles and drawn data (bars, trees,
  sparklines in characters); light, shadow and CSS motion do not apply.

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
- No empty rectangle, gradient or stripe standing in for a photograph.
- When `<photos>` lists photographs, every real thing of the product it covers (a loaf, a
  dish, a room, a garment) is shown with them: `<img>` of those files, `object-fit: cover`, a
  written `alt`, treated by the means of the direction (crop, frame, light, overlap). Drawings and icons keep their place wherever the direction chooses them (a map, a step, a mark, an illustrated detail); what fails is a drawing standing in for the photo of a real thing: it reads as made by a machine. Without a
  photo, draw the thing as an authored inline SVG in one consistent style (same stroke, same light, same palette),
  recognisable as the object it is.
- No emoji or Unicode glyph as an icon: icons are inline SVG in one stroke weight.

## 4. Refuse

- A small uppercase label (kicker) above a heading.
- Hard offset shadows with no blur, unless the direction you committed to is truly that.
- Violet or lavender anywhere in the page's own design.
- Gradient text; blur that covers nothing; a coloured side border on cards.
- A row of same-size cards of icon plus heading plus text as the page structure.
- Bordered boxes on a plain ground with one accent, and the dark dashboard with gradient glows:
  they are what every other product already looks like.

## 5. Verify before answering

- Body and secondary text at 4.5:1 contrast or better; on a coloured surface, tint the
  secondary text from that hue, never plain grey.
- One primary action per screen, and it names its action.
- Prices in tabular figures; headings balanced; more space above a heading than below it.
- Shadows, if any, carry an offset and a soft blur.
- Style the parts browsers leave default: text selection, focus ring, link underline offset.
- Hover, press and focus-visible states are written in the CSS, and the live part animates.
- Squint at it: one thing leads, the planes separate, no region looks unfinished. If it could
  be any dashboard or any template, redraw it before answering.

## Answer

Exactly ONE fenced ```html block holding ONE self-contained HTML file, and nothing else:
inline `<style>`, no script, no external file other than the Google Fonts `<link>` and the files
of `<photos>`. Never put
a ``` fence inside the file: the code that reads your answer refuses it and asks again.
