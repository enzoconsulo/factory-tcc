---
id: interface-terminal
version: 1
origin: "written on 2026-11-21 from facts of no-color.org (the NO_COLOR convention), the ECMA-48 / ANSI SGR colour and weight codes, Unicode East Asian Width (UAX #11) and WCAG 2.2 (1.4.1 use of colour); no text copied"
license: "facts of public conventions and standards (no-color.org, ECMA-48, Unicode, W3C); no text copied"
reviewed: 2026-11-21
remove-when: "running terminal output built with and without this entry shows no difference in width, colour handling, alignment and plain-text fallback, or no active project prints to a terminal"
proof: "run the tool with COLUMNS=80: no line passes 80 columns; with NO_COLOR=1 and with stdout redirected to a file: no escape byte; with colour forced: only 16-colour and weight codes, no background; a name with accents and a wide character keeps the columns"
labels: interface-terminal
---

## Precedence

- The project's `DESIGN.md`, when it exists, decides direction, palette, type and every
  rule it names. This entry is the floor under it: where they disagree, `DESIGN.md` wins.

## Width

- Output fits 80 columns. Read the real width (the terminal size, or `COLUMNS`) and cut a
  value that does not fit on purpose, with `…`; never let the terminal wrap a row.

## Colour

- Only the 16 ANSI colours, assigned by role: error, warning, success and one accent. No
  painted background, no fixed 24-bit colour; readable on a light and on a dark terminal.
- Colour is never the only signal: a word or a symbol goes with it (`error:`, `✓`, `!`).
- `NO_COLOR` set to anything, `TERM=dumb`, or output that is not a terminal (a pipe, a file)
  give plain text with no escape sequence at all, cursor moves included.

## Layout

- Hierarchy by weight (bold, dim), an indent of 2 and a blank line between groups.
- Tables align by display width, not by character or byte count: accented letters and wide
  characters (CJK, emoji) keep the columns straight. Numbers align right.
- One glyph set across the tool, with an ASCII fallback when the locale is not UTF-8.

## Progress

- Progress shows only on a terminal, goes to stderr, and is erased when the work ends.

## Full screen

- A full-screen view gives the terminal back on exit (cursor, main screen, input mode),
  also on an error and on Ctrl+C.
- It redraws when the window is resized, shows its keys in a footer line, and works at
  80×24.

## Errors

- An error is one line: what happened and how to fix it
  (`config.toml: unknown key "colour"; did you mean "color"?`).
