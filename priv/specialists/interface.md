---
id: interface
version: 4
origin: "distilled from anthropics/skills frontend-design (2026-10-26), pbakaus/impeccable and Nutlope/hallmark gates.md (2026-10-27)"
license: "frontend-design: see the skill's LICENSE.txt; impeccable: Apache-2.0; hallmark: MIT"
reviewed: 2026-10-27
remove-when: "the contrast check and the screenshots show no difference against the generic role, or the factory stops generating screens"
proof: "screenshot of the screen (capture script) + automated AA contrast check"
labels: interface
---

## Visual base

- Every colour and every space value comes from one named scale. Colour: tokens in the theme
  (4-6 base values); spacing: multiples of 4px. A component rule only references them, never
  states its own value. This holds when you EXTEND an existing stylesheet: values already
  there that bypass the scale (an inherited colour, a 6px or 10px gap) are moved onto it in
  the same change, rounded to the nearest step, even where the old look must be kept.
- An accent colour that carries TEXT needs its own `-ink` token (`--color-primary-ink`):
  same hue and chroma, lightness adjusted for the text role. One tone rarely serves both
  as text and as a button background (Nutlope/hallmark, "button ink" gate).
- One type family, or two clearly distinct, with a defined scale. Running text up to ~80
  characters per line.
- Table and cost numbers use tabular figures, right-aligned, without line breaks.

## Hierarchy

- One primary action per screen, visibly the strongest. The others at lesser weight.
- Avoid the generic kit: identical cards, grey shadows, background gradients, big number +
  small label, "->" on every button.
- Motion only when it answers a user action; respect `prefers-reduced-motion`.

## States (every screen and every list)

- Empty: says what it is and invites action ("No tasks yet - create a project").
- Loading: shows progress without shifting the layout.
- Error: a failed load is its own state, never the empty one, and it replaces the content
  that did not arrive. Same place, two parts: (1) a sentence stating the failure outright,
  as the user's request that did not complete (a state description such as "unavailable"
  or "no data" does not say that anything went wrong); (2) the step to take now, with the
  control that performs it inside the message (a button that runs the load again, and the
  cause they can check). Own words, never built from the thrown exception, a status
  code, a vague "something went wrong" or an apology. Always handle the rejection of the
  data call in code.

## Accessibility (a floor, not decoration)

- AA contrast: 4.5:1 for normal text, 3:1 for large text and control outlines, in every theme.
- Visible focus on every interactive element; full keyboard navigation.
- Colour is never the only state signal (status carries text or an icon).
- The layout works at 1400px and at 390px with no horizontal scroll.

## Text

- User language, active voice, consistent action names across the flow. Values with unit and
  local format (`$0.41`, ISO or local dates).

## Proof

- Before/after screenshots at the declared widths, in `_management/evidence/<task>/`, and an
  automated contrast check over the theme's text/background pairs.
