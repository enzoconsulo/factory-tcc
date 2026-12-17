---
id: motion-ui
version: 1
origin: "distilled on 2026-11-16 from emilkowalski/skills review-animations/STANDARDS.md @ 64eb3de. One source rule narrowed, not copied: the source says never ease-in on UI; here ease-in is kept for an exit, where nobody waits on the motion, and banned on entrances and responses. The 300 ms ceiling for small UI and the 30-80 ms stagger were tightened to 200 ms and 50 ms."
license: "MIT (emilkowalski/skills); values cited, no text copied"
reviewed: 2026-11-16
remove-when: "a check over the CSS (no transition: all, durations in range, reduced-motion and hover guards) shows no difference against the generic role, or the factory stops generating screens"
proof: "grep the CSS: no transition: all, no width/height/top/left in a transition, every duration at most 300 ms, a prefers-reduced-motion block and :hover only under (hover: hover); open and close the menu with a slowed animation in DevTools"
labels: motion-ui
---

## What animates

- Only `transform` and `opacity`. Never `width`, `height`, `top`, `left`, `margin` or
  `padding`: they relayout every frame. Never `transition: all`, and never a shorthand with
  no property (`transition: 200ms` means `all`): name each property.
- A hidden element cannot fade: `display: none` and the `hidden` attribute end the motion.
  Close with `opacity: 0`, a transform and `visibility: hidden` (plus `pointer-events: none`),
  and set `inert` or `aria-hidden` from the script.
- Never `scale(0)`: start from `scale(0.95)` and `opacity: 0`.

## Duration and curve

- Direct response (press, toggle, small popover): 100-200 ms. A panel, drawer or menu
  entering or leaving: 200-300 ms. Nothing on an interface above 500 ms.
- Exit faster than entry: the closed state carries the short transition, the open state the
  longer one.
- Enter with `ease-out`; exit with `ease-in` (it is leaving, nobody waits on it). Never
  `ease-in` on an entrance or a response, never `linear` on an interface (only constant motion
  such as a spinner). The project's own curve is declared ONCE as a custom property
  (`--ease-out: cubic-bezier(0.23, 1, 0.32, 1)` in `:root`) and every transition reads it
  through `var()`.

## Origin and frequency

- Motion starts at its trigger: a menu under a button scales from the edge it hangs from
  (`transform-origin: top right`), a side panel slides in from its own side. A centred modal
  keeps `center`.
- An action repeated many times a day, or started from the keyboard (a shortcut, Escape),
  does not animate: it opens and closes instantly.
- Use `transition`, not `@keyframes`, for anything that opens and closes: a transition reverses
  from where it is when the user changes their mind; keyframes restart from zero.

## Guards

- `:hover` effects live only inside `@media (hover: hover)`: touch screens fire a hover on tap
  and leave it stuck.
- `@media (prefers-reduced-motion: reduce)` removes the movement (`transform: none`, no slide,
  no scale) and KEEPS the opacity fade. Zeroing every duration with `*` is not reduced motion,
  it is no feedback.
- Staggered items: at most 50 ms per item and a handful of items; never block input while it
  plays.
