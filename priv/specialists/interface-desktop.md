---
id: interface-desktop
version: 2
origin: "written on 2026-11-21 from facts of the Apple Human Interface Guidelines for macOS (windows, menus, keyboard shortcuts, alerts) and WCAG 2.2 (1.4.3 contrast, 2.1.1 keyboard, 2.4.3 focus order, 2.4.7 focus visible, 2.5.8 target size, 4.1.2 name, role, value); no text copied"
license: "facts of public platform guidelines and of WCAG 2.2 (W3C); no text copied"
reviewed: 2026-11-22
remove-when: "a read of desktop windows built with and without this entry shows no difference in resizing, keyboard reach, shortcuts, unsaved-change prompts and accessible names, or no active project ships a desktop app"
proof: "read the window source: a minimum size is declared, a column and a row take a weight and nothing sits at an absolute position or a fixed size, save is bound to the platform shortcut and the window closes from the keyboard, closing with a change asks first, themed widgets wherever the toolkit has one, no literal colour outside the theme file"
labels: interface-desktop
---

## Precedence

- The project's `DESIGN.md`, when it exists, decides direction, palette, type and every
  rule it names. This entry is the floor under it: where they disagree, `DESIGN.md` wins.

## Window

- The window is resizable and declares a minimum size. Content follows the size through
  layout weights, stretch factors and splitters, never through absolute positions.
- The window takes the system theme (light, dark, high contrast) and the system scale.
  Sizes are logical units, never fixed image pixels, so text and icons stay sharp at 150%
  and 200%.
- Where the toolkit ships a themed (native) widget set beside a classic one, every widget
  comes from the themed set, and colour and font go through its style mechanism.
- No literal colour in the window code: a colour is the system's or a name from the
  project's theme.

## Keyboard

- Every action is reachable from the keyboard.
- The platform's usual shortcuts work and are shown next to their menu items: save, undo,
  copy, paste, find and close (Ctrl on Windows and Linux, Cmd on macOS).
- Tab order follows the visual order and focus is always visible.
- Esc cancels a dialog or a running operation; Enter triggers the default button.

## Commands

- A menu bar or a command palette lists every command. A context menu only repeats commands
  found there; it never holds one of its own.
- File open and save dialogs and message boxes are the system's own.

## Work and data

- Work that may take more than 100 ms runs off the UI thread, with progress shown and a way
  to cancel; the window keeps repainting and answering meanwhile.
- Closing with unsaved changes asks first and names what would be lost ("Save changes to
  report.csv?"), with save, discard and cancel.

## Density

- Pointer density: targets of 24 px or more, list and table rows 24 to 32 px high.

## Feedback

- A validation error sits next to its field and says how to fix it. A success never opens a
  dialog: the result itself, an inline message or the status bar shows it.

## Accessibility

- Every control has an accessible name, icon-only buttons and image toggles included.
- Contrast is 4.5:1 for text and 3:1 for control outlines, in every theme.
