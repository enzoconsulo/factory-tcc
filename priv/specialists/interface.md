---
id: interface
version: 5
origin: "distilled on 2026-11-16 from pbakaus/impeccable craft-floor.md @ d41d986, vercel-labs/web-interface-guidelines command.md @ 434b7f9, Leonxlnx/taste-skill SKILL.md @ f6b7657, addyosmani/agent-skills frontend-ui-engineering @ 39b723c and blader/humanizer @ b48c832; keeps the v4 rules from anthropics/skills frontend-design (2026-10-26) and Nutlope/hallmark gates.md (2026-10-27)"
license: "impeccable: Apache-2.0; web-interface-guidelines: MIT; taste-skill: MIT; agent-skills: MIT; humanizer: MIT; hallmark: MIT; frontend-design: see the skill's LICENSE.txt"
reviewed: 2026-11-16
remove-when: "the contrast check and the screenshots show no difference against the generic role, or the factory stops generating screens"
proof: "screenshot of the screen (capture script) + automated AA contrast check"
labels: interface
---

## Precedence

- The project's `DESIGN.md`, when it exists, decides direction, palette, type and every
  rule it names. This entry is the floor under it: where they disagree, `DESIGN.md` wins.

## Tokens, colour and type

- Every colour and space value comes from one named scale: 4-6 colour tokens in `:root`,
  spacing in multiples of 4px. Outside `:root` a colour is always `var(--token)`, shadows,
  focus rings and overlays included: no hex, `rgb()`, `rgba()` or `hsl()`.
- Values already in the stylesheet that bypass the scale (a stray hex, a 6px gap, 10px
  padding) move onto it in the same change, rounded to the nearest step, even where the old
  look must stay.
- An accent that carries text gets its own `-ink` token (same hue, lightness set for text).
- AA contrast for every text/background pair the theme resolves: 4.5:1 for body text, 3:1
  for large text and control outlines.
- Running text 65-75ch wide at most.
- Prices, costs and table numbers: `font-variant-numeric: tabular-nums`, right-aligned, no
  wrap, with currency and unit (`$0.41`, `12.5 kg`).

## Layout

- One primary action per screen, visibly the strongest; the rest at lesser weight.
- The screen reads at 390 and at 1280 px wide with no horizontal scroll.
- A sticky or fixed bar reserves its own space and never covers content or the focused
  element.
- Every `img` has `width` and `height`.

## States

- Every interactive element: hover, a `:focus-visible` ring (never `outline: none` without
  one), active, disabled, and loading while its request runs.
- Every data view: loading without layout shift; empty that says what it is and offers the
  next action; error as its own state, never the empty one, saying which request failed and
  holding the control that retries. Own words: no raw exception, status code or apology.
  Always handle the rejection of the data call in code (`.catch` or `try`).

## Forms and touch

- Touch targets of 44px or more on phones; inputs at 16px or more.
- Every field has a `<label>` and an `autocomplete` value; its error sits next to it.
- Paste is never blocked.
- Motion answers a user action. Every `transition` or `animation` is switched off in a
  `@media (prefers-reduced-motion: reduce)` rule.

## Refuse, unless `DESIGN.md` asks

- Gradient text; glass or blur as the default surface; a card with a coloured side border;
  a grid of same-size icon cards; a small label above every heading; emoji as icons; hard
  offset shadows with no blur. These are the generic template look.

## Text

- Labels name the specific thing. A button says verb and object ("Export shipments", not
  "Continue"). No decorative headings, no filler sentences, no placeholder copy left in.
