Step S - SCREEN SKETCH: `{{id}}`.

You are drawing ONE screen of the product, finished, for the client to approve and the builders to
port. The message prefix carries the request, the map of all the screens, the design contract
(`<design>`) and the final screen of the direction (`<final_screen>`).

The screen:

{{screen}}

- The SAME product as the final screen: its palette, families, components, depth, icons,
  navigation (with this screen current) and motion, with the same CSS values. Nothing of the
  contract is redrawn in another way.
- Its OWN composition: the signature element of this screen leads, a third of the first view or
  more, and what surrounds it is quiet. Never the final screen with other words.
- Real content in the language of the request, plausible to the last figure, consistent with the
  other screens (the same names and amounts). The frame is {{frame}} and no region is over a third
  empty.
- A screen with little to say (an error, a not-found, a confirmation, an empty list) leads with a
  photo of `<photos>`, a drawing in the product's own illustration style, or the object it speaks
  of, whole;
  never an empty card, sheet or frame blown up to fill the view.
- {{fit}}
- What is live moves, controls answer hover, press and focus, in CSS, with a
  `prefers-reduced-motion` rule; the screen is complete at every instant, with the animation off
  too: nothing starts hidden.
- Body and secondary text at 4.5:1; icons are inline SVG in one stroke weight; no emoji, no grey
  box standing in for a picture. A real thing with a photo in `<photos>` is shown with it, the
  same way the final screen shows it; drawings and icons go where the final screen put them.

## Answer

Exactly ONE fenced ```html block holding ONE self-contained HTML file, and nothing else: inline
`<style>`, no script, no external file other than the Google Fonts `<link>`s of the final screen and
the files of `<photos>`.
Never put a ``` fence inside the file.
