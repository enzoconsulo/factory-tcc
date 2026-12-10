---
surface: web
colors:
  ground: "#12151b"
  raise: "#1c212a"
  deep: "#171b22"
  ink: "#f3f6fa"
  soft: "#9aa7b8"
  dim: "#8593a8"
  night: "#08131f"
  build: "#62b6ff"
  test: "#ffc061"
  review: "#3fe0c5"
  bad: "#ff6f5e"
  done: "#dfe9f5"
typography:
  headline:
    fontFamily: "Instrument Sans"
    fontSize: 56px
    fontWeight: 600
    lineHeight: 1
  figure:
    fontFamily: "Instrument Sans"
    fontSize: 44px
    fontWeight: 600
    lineHeight: 1
  clock:
    fontFamily: "Instrument Sans"
    fontSize: 20px
    fontWeight: 600
    lineHeight: 1.2
  section:
    fontFamily: "Instrument Sans"
    fontSize: 17px
    fontWeight: 600
    lineHeight: 1.3
  lead:
    fontFamily: "Instrument Sans"
    fontSize: 16px
    fontWeight: 400
    lineHeight: 1.45
  body:
    fontFamily: "Instrument Sans"
    fontSize: 14px
    fontWeight: 400
    lineHeight: 1.45
  note:
    fontFamily: "Instrument Sans"
    fontSize: 13px
    fontWeight: 400
    lineHeight: 1.4
  axis:
    fontFamily: "Instrument Sans"
    fontSize: 12px
    fontWeight: 400
    lineHeight: 1.4
rounded:
  cell: 5px
  bar: 8px
  control: 10px
  card: 12px
  panel: 18px
  pill: 999px
spacing:
  xs: 4px
  sm: 10px
  md: 18px
  lg: 20px
  xl: 26px
  gutter: 32px
---

## Overview

Night run: a control room after dark. The page is a deep slate lit by three wide lights (blue, teal, amber), panels float over it, and only what is happening right now glows. The operator opens it to see one thing first: agents at work, as bars growing towards a bright "now" line.

Each project page opens with the situation in words ("Four agents working", "Between tasks", "Blocked: 2 tasks need you"), one sentence with the figures, and four views of the same project: Run, Flow, Board, Team.

Depth has three planes: the lit ground; raised panels, with a highlight along the top edge and a soft shadow; and what glows, which is only what is alive or selected.

## Colors

- `ground`: the page, under the three lights. `raise` and `deep`: the top and bottom of a panel's gradient. `night`: text on a light or coloured surface.
- `ink`: main text. `soft`: secondary text. `dim`: hours, zeros, what is off.
- `build` is building, `test` is testing, `review` is in review and what passed, `bad` is sent back, blocked or wrong, `done` is finished. The five mean the same on every screen and decorate nothing.
- Lines are white at 8%; the highlight at the top of a surface is white at 7%.

A colour always comes with a word or an icon. Finished is pale, not green: colour means moving now.

daisyUI theme: base-100 ground, base-200 deep, base-content ink, primary ink with night text, success review, warning test, error bad; radius-field 10px, radius-box 18px, depth 0, noise 0. There is one theme.

## Typography

Instrument Sans, variable in weight and width, served as woff2 by the app. Figures are tabular everywhere.

- `headline` is the only h1: 56px, width 88%, letter-spacing -0.035em; 40px at 900px and below. The sentence under it is `lead`, `soft`, with its figures in `ink`.
- `figure` is the one big number of a panel, width 88%.
- h2 is `section`. Never skip a heading level.
- Nothing below 12px. Sentence case everywhere.
- Money has two decimals; "US$" in running text.

## Layout

- Content stops at 1440px, with a 32px gutter (16px at 900px and below).
- Header of 68px: mark, pill navigation with the open project in it, data source, New project.
- Title block: the title and its sentence on the left; queues and autopilot on the right, bottom-aligned. The views are pills under it, with the run state at the far right.
- 20px between panels; 22px 26px inside one.
- Run: the timeline at full width, then tasks, spend and latest in 1.55, 1, 1. Flow: the drawing at full width, then who works and spend. At 1100px and below everything stacks; the agents become two by two.
- Nothing scrolls the page sideways, at 1280px or 390px.

## Components

**Panel.** Gradient from `raise` to `deep`, radius 18px, inner line of 1px, a highlight along the top and a long soft shadow. It is the only surface.

**Primary button.** White to pale blue, `night` text, blue light under it; it rises 1px on hover. One per screen. **Secondary button.** White at 7% with an inner line. Both 42px or more, radius 10px, 600. Destructive: `bad` text on `bad` at 10%. Disabled: no fill, `dim` text.

**Pills.** The navigation: a rounded trough, the current one raised inside it.

**Focus.** 2px `test` outline, 3px off, on every control.

**Timeline.** One lane of 34px per task, up to eight; bars of 16px by role, 22px while the agent works. A coral cut at the end says the attempt was sent back. The "now" line is white with a blue halo; after it, faint stripes. At rest the tape stops at the last activity, the hours become the wall clock, and Replay plays the recorded run.

**Agent card.** Role with its icon, the clock, the task, its id. Up to four in a row, with the colour of the role lit from below. At rest they show the last four that finished.

**Cells.** One square per task, in the order done, in review, testing, building, waiting.

**Spend.** The figure, the cap as a dashed line when there is one, and the area of what was spent, attempt by attempt. A white point marks today.

**Flow.** Waiting, builds, tests, reviews, approved; the thickness of a line is its count. The ways back are coral at a third of its strength and without glow: the way forward leads. Points of light run along the lines only while an agent works. On a phone it stands up.

**Board.** Seven columns; an empty one keeps only the room of its name. A task is a raised card: id, cost, title, note. One sent back or blocked is coral. A long column that nobody works on shows twelve and "Show all".

**Team.** A table with the first-attempt share as a small bar, beside the pending lessons, clamped to four lines.

**Fields.** Label above, dark well, 1px border, radius 10px, 44px high.

**Empty state.** The shape of what will come, faint, with one sentence and the next step.

## Motion

- Entering a view: panels rise 10px in 0.5s, 0.07s apart, once; the bars grow from the left once.
- Alive: the tape slides under the "now" line, the bar of a working agent grows and a light sweeps across it, clocks count. It all stops when the agents stop.
- Answering: a button rises or presses, a lane changes place in 0.6s with `cubic-bezier(.2,.8,.2,1)`, a cell changes colour in 0.5s.
- Only `transform` and `opacity` move, and the width of a growing bar.
- `prefers-reduced-motion` turns all of it off, Replay and the running points included.

## Do's and Don'ts

- Do make the first thing on a screen the work itself.
- Do let only the living glow.
- Do show the last activity at rest, never an empty screen.
- Don't use a colour that does not mean one of the five states.
- Don't build a page from cards of the same size.
- Don't put a coloured side border on anything, or an uppercase label above a heading.
- Don't use gradient text, or a number without saying what it counts.
