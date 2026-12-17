---
id: a11y-wcag
version: 1
origin: "distilled from addyosmani/web-quality-skills skills/accessibility/SKILL.md @afa8da942115f2961fdbfa80807ea0b232ff6c00 (2026-08-24); every number checked against W3C WCAG 2.2 (w3.org/TR/WCAG22, consulted 2026-11-07). Three source errors corrected, not copied: large-text threshold, the obsolete `clip` in the visually-hidden class, and `role=presentation` on an empty `alt`."
license: "MIT (web-quality-skills); WCAG facts cited by criterion number, no normative text copied"
reviewed: 2026-11-07
remove-when: "the axe run and the keyboard pass show no difference against the generic role, or the factory stops generating forms and booking flows"
proof: "npx @axe-core/cli <url> (or @axe-core/playwright inside the E2E) with zero violations, plus a keyboard-only pass"
labels: a11y
---

## Scope

Covers what `interface` does not: WCAG 2.2 AA on forms, dialogs and pointer interaction.
Contrast, visible focus and `prefers-reduced-motion` basics live in `interface`.

## Name, role, value (4.1.2) and labels (3.3.2)

- Every control has an accessible name from a `<label for>` (or wrapping label). A
  `placeholder` is not a label. An icon-only button needs `aria-label` or hidden text.
- Prefer the native element (`button`, `input`, `select`, `dialog`). `div role="button"`
  needs `tabindex="0"` and Enter/Space handling, and a native button must not get both.
- `alt=""` alone marks an image as decorative; `role="presentation"` on top is redundant.
- Hidden-but-readable text: `position:absolute; width:1px; height:1px; overflow:hidden;
  clip-path:inset(50%); white-space:nowrap`. The `clip` property is obsolete.

## Form errors (3.3.1, 4.1.3)

- An invalid field carries `aria-invalid="true"` and `aria-describedby` pointing at the
  error message's id; the message names the problem in text, not only in colour.
- Announce a new error without stealing focus, via `role="alert"` or an `aria-live` region
  that already exists in the DOM before the text is inserted. On a failed submit, move focus
  to the first invalid field.
- Mark required fields with `required` or `aria-required`, and clear `aria-invalid` once fixed.

## Focus (2.4.7, 2.4.11)

- Never `outline: none` without a replacement; use `:focus-visible` with at least 3:1
  contrast against the neighbouring colours (1.4.11).
- A sticky header or footer must not fully cover the focused control: set
  `scroll-margin-top`/`scroll-margin-bottom` to the bar's height.
- Dialog: native `<dialog>` with `showModal()` traps focus and closes on Escape; with a
  custom `div`, trap Tab yourself and set `role="dialog"`, `aria-modal="true"` and
  `aria-labelledby`. Move focus inside on open and return it to the opener on close (2.1.2).

## Pointer and input (2.5.7, 2.5.8, 3.3.8)

- Targets are at least 24x24 CSS px (`min-width`/`min-height`), unless inline in text or
  with enough spacing between neighbours; 44px is the comfortable target for touch.
- Anything done by dragging (reordering, sliders, time ranges) has a single-click
  alternative: buttons, a select, or a typed value.
- Authentication does not depend on memorising or retyping: allow paste and
  `autocomplete="username"`/`"current-password"` on credentials, and offer a passkey or an
  emailed link.

## Contrast and motion

- Text is 4.5:1, or 3:1 when large: 18pt (24px) or 14pt bold (about 18.66px). Control
  borders and icons are 3:1.
- Animation sits inside `@media (prefers-reduced-motion: no-preference)`, or is neutralised
  in a `reduce` block; essential motion is the only exception.

## Proof

- `npx @axe-core/cli http://localhost:3000` (or `AxeBuilder` from `@axe-core/playwright`)
  reports zero violations. A clean axe run is not conformance: tab through the whole flow
  and open and dismiss the dialog by keyboard.
