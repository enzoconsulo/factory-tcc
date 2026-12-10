---
surface: web
colors:
  ground: "#0c3550"
  deep: "#08283e"
  raise: "#12425f"
  line: "#34688a"
  ink: "#f6f1e3"
  bright: "#ffffff"
  soft: "#b9d0de"
  ok: "#6fe3a3"
  warn: "#ffc247"
  bad: "#ff9482"
typography:
  headline:
    fontFamily: "Schibsted Grotesk"
    fontSize: 44px
    fontWeight: 800
    lineHeight: 1.05
  section:
    fontFamily: "Schibsted Grotesk"
    fontSize: 18px
    fontWeight: 700
    lineHeight: 1.25
  name:
    fontFamily: "Schibsted Grotesk"
    fontSize: 17px
    fontWeight: 700
    lineHeight: 1.3
  state:
    fontFamily: "Schibsted Grotesk"
    fontSize: 15px
    fontWeight: 700
    lineHeight: 1.4
  body:
    fontFamily: "Schibsted Grotesk"
    fontSize: 14px
    fontWeight: 400
    lineHeight: 1.45
  note:
    fontFamily: "Schibsted Grotesk"
    fontSize: 13px
    fontWeight: 400
    lineHeight: 1.4
  label:
    fontFamily: "Schibsted Grotesk"
    fontSize: 12px
    fontWeight: 400
    lineHeight: 1.4
  count:
    fontFamily: "Red Hat Mono"
    fontSize: 20px
    fontWeight: 500
    lineHeight: 1.3
  cost:
    fontFamily: "Red Hat Mono"
    fontSize: 18px
    fontWeight: 700
    lineHeight: 1.2
  data:
    fontFamily: "Red Hat Mono"
    fontSize: 13px
    fontWeight: 400
    lineHeight: 1.4
rounded:
  track: 1px
  chip: 3px
  control: 4px
  board: 6px
spacing:
  xs: 4px
  sm: 8px
  md: 12px
  lg: 16px
  xl: 24px
  gutter: 28px
---

## Overview

Signal box: a railway interlocking diagram on Prussian-blue enamel with cream engraving. Each project is a line; each task state is a track section that lights when occupied. One operator watches for hours and a room sees it projected, so the run state must be legible from a distance and nothing moves without cause.

The page is dark, flat and ruled. Depth comes from three blues (`deep`, `ground`, `raise`) and 1px `line` rules, never from shadows. Cream is the normal voice; green, amber and coral are signals only.

Each screen opens with a headline that states the situation in words ("5 things need you"), then one `soft` sentence with the key figures in `ink` mono.

## Colors

- `ground`: page background; text on cream buttons.
- `deep`: header bar, boards, tables, field wells.
- `raise`: row hover and secondary button hover.
- `line`: 1px borders, dividers, meter bed, empty track section.
- `ink`: main text, occupied track section, primary button, section rule.
- `bright`: primary button hover only.
- `soft`: secondary text, column labels, zeros, timestamps, link underlines, field borders.
- `ok`: running, pass. `warn`: waiting for a person or quota, and the focus ring. `bad`: blocked, fail, error.

A signal colour always comes with an icon or a word. Done is `soft`, not green: green means moving now. In a track, only In progress of a running project is `ok` and only a non-zero Blocked is `bad`; other occupied sections are `ink`.

daisyUI theme: base-100 ground, base-200 deep, base-300 raise, base-content ink, primary ink, primary-content ground, success ok, warning warn, error bad; content on signals is ground; radius-field 4px, radius-box 6px, depth 0, noise 0. Do not ship another theme.

## Typography

Schibsted Grotesk for words; Red Hat Mono with tabular figures for everything compared or copied: task ids, US$, percentages, counts, timestamps, console lines. Serve both as woff2 from the app; never link a CDN.

- `headline` is the only h1; 34px at 900px and below. The sentence under it is 15px.
- h2 is `section`, except project names in rows, which use `name`. Never skip a heading level.
- Headings use letter-spacing -0.015em and balanced wrapping.
- Nothing below 12px. Sentence case everywhere.
- Money: two decimals; "US$" in running text, or in the column header when every cell is money. Figures right-align in tables.

## Layout

- Full-width header, min 52px. Main has a 28px gutter (16px at 900px and below); content stops at 1384px, centred.
- Headline block: 24px above, 16px below, primary action at the right, bottom-aligned; it wraps under on a phone.
- 24px between blocks, 28px between two columns. More space above a heading than below it.
- Project row grid: 232px, flexible track, 132px cost; 20px gap. At 900px and below: name and 96px cost on the first line, track beneath in four columns with a label over each count. Two-column areas stack.
- Nothing exceeds the viewport at 390px, and nothing has a fixed width over 358px.

Other screens, same parts:

- Project board: headline, run state and total cost first; then autopilot and queue controls in one ruled strip; the seven-column task board; then team table beside pending lessons. At 390px, columns stack, empty ones collapsing to their header, and each team row becomes label and value lines.
- Awaiting approval: the conception panel sits above everything else on the project board.
- Console: the log at full width, newest first.
- New project: one column, max 640px.

## Components

**Header.** `deep`, 1px `line` below. Track glyph and "Factory panel" (16px, 800), then Projects and Console. Links are `soft`, no underline; hover `ink` with a 3px `line` rule; current page `ink`, 700, 3px `ink` rule. At the right, the data source in a dashed `line` chip.

**Primary button.** Cream fill, `ground` text, 15px 700, min height 44px, padding 10px 18px, radius 4px. Hover `bright`, active `soft`. One per screen; the label names the action.

**Secondary button.** Same shape, transparent, 1px `ink` border, `ink` text; hover `raise`. Destructive: `bad` border and text. Disabled: dashed `line` border, `soft` text, no hover.

**Links.** `ink`, 1px `soft` underline offset 4px; hover 2px `ink`.

**Focus.** 2px `warn` outline, 3px offset, on every control. Selection: cream with `ground` text.

**Board of rows.** The main container: `deep`, 1px `line`, radius 6px. Rows have 12px 16px padding, `line` dividers, `raise` on hover. Column labels sit above it in `label`, `soft`.

**Track.** Seven equal sections, 4px gap, in task-state order. `count` centred over a 6px bar; a zero is `soft` over a 2px `line` bar. Expose it as one image with a text label listing all states.

**Run state.** 16px outline icon (1.8 stroke) plus word in `state`: play Running, triangle Awaiting approval, clock Quota pause with its time, check Done, struck circle Blocked.

**Cost.** Right-aligned `cost` figure, 4px meter (`line` bed, `ink` fill), "cap 25.00" in `label`. At the cap the fill turns `bad`.

**Section list (Needs you).** h2 over a 2px `ink` rule; items with 8px padding and `line` dividers: icon, text with a `note` line, link at the right.

**Console line.** `data` size: 72px `soft` time, event, right-aligned outcome (model, cost, or pass/fail in signal colour). 6px padding, `line` divider. The list is a polite live region.

**Task board.** Seven columns inside one `deep` board, separated by `line` rules; each head is a name and count over its track bar. A task is a ruled block: mono id, title, `note` for specialist and cost. A blocked task shows icon and full reason in `bad`.

**Team table.** A board with `label` headers; ids and figures mono, rejection text wraps.

**Lesson.** Text at max 70ch, clamped to four lines with a "Show all" link; Promote and Reject as secondary buttons below.

**Direction gallery.** Full preview images, each framed by 1px `line`, name and "Choose this direction" beneath; three across, stacked on a phone. The chosen one has a 2px `ink` frame and a check with "Chosen".

**Fields.** 14px 700 label above; `deep` well, 1px `soft` border, radius 4px, padding 10px 12px, min height 44px; help in `note`, `soft`. Error: `bad` border plus icon and message. Placeholders never replace labels.

**Toggles.** Off: `line` bed, `soft` knob; on: `ok` bed, `ground` knob; with the word On or Off.

**Empty state.** One sentence in the normal place of the content, with the next action.

## Do's and Don'ts

- Do make the headline count what needs a person.
- Do keep zeros visible but unlit, so occupied sections stand out.
- Do say why something is blocked, beside it.
- Do keep the screen still: live data replaces in place, with no pulsing or sliding.
- Don't use daisyUI defaults: no stat tiles, shadowed cards, badge pills or sidebar.
- Don't build a page from same-size cards of icon, heading and text.
- Don't put a coloured side border on anything, or an uppercase label above a heading.
- Don't use shadows, gradients, gradient text, glass or blur.
- Don't use violet or lavender, or any colour outside the palette.
- Don't use a signal colour as decoration.
- Don't add train pictures or railway vocabulary; the track is the only metaphor.
