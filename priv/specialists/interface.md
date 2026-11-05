---
id: interface
version: 2
origin: "distilled from anthropics/skills skills/frontend-design/SKILL.md (consulted 2026-10-26), pbakaus/impeccable and Nutlope/hallmark skills/hallmark/references/gates.md (mined 2026-10-27)"
license: "frontend-design: see the skill's LICENSE.txt; impeccable: Apache-2.0; hallmark: MIT"
reviewed: 2026-10-27
remove-when: "the contrast check and the screenshots show no difference against the generic role, or the factory stops generating screens"
proof: "screenshot of the screen (capture script) + automated AA contrast check"
labels: interface
---

## Visual base

- Colour lives in named tokens (4-6 base values in the theme), never in a loose hex inside a
  component. Changing the identity means changing the theme, not hunting for classes.
- An accent colour that carries TEXT (active link, highlight icon) on a background far from
  its own button pair needs its own token, not the same value used as a button background.
  The same tone rarely serves both ends: light enough to contrast with the page background
  and dark enough for the light button text on top of it. Name the second token with the
  `-ink` suffix (`--color-primary-ink`), same hue and chroma as the original, lightness
  adjusted only for the text role (Nutlope/hallmark, "button ink" gate).
- One type family, or two clearly distinct, with a defined scale (size, weight, line height).
  Running text up to ~80 characters per line.
- Spacing on a single scale (multiples of 4px). Table and cost numbers use tabular figures,
  right-aligned, without line breaks.

## Hierarchy

- One primary action per screen, visibly the strongest. The others at lesser weight.
- Border, divider, numbering and label only when they carry information. Numbering only for
  a real sequence.
- Avoid the generic kit: identical cards with the same radius and grey shadow, background
  gradients, big number + small label by default, "->" on every button, an uppercase label
  above everything.
- Motion only when it answers a user action and shows what changed; respect
  `prefers-reduced-motion`.

## States (every screen and every list)

- Empty: says what it is and invites action ("No tasks yet - create a project").
- Loading: shows progress without shifting the layout.
- Error: says what happened and how to fix it, without apologising and without system jargon.

## Accessibility (a floor, not decoration)

- AA contrast: 4.5:1 for normal text, 3:1 for large text and control outlines, in light and
  dark themes.
- Visible focus on every interactive element; full keyboard navigation.
- Colour is never the only state signal (status carries text or an icon).
- The layout works at 1400px and at 390px with no horizontal scroll.

## Text

- User language, active voice, consistent action names across the flow ("Turn on autopilot"
  then "Autopilot on"). Values with unit and local format (`$0.41`, ISO or local dates).

## Proof

- Before/after screenshots at the declared widths, kept in `_management/evidence/<task>/`.
- An automated contrast check over the theme tokens (the text/background pairs in use).
