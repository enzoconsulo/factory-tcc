---
id: design-system
version: 2
origin: "distilled from wshobson/agents plugins/ui-design/skills/design-system-patterns/SKILL.md @4bde3168b43c0655c4d00ea2726e631719908a6d (MIT); Tailwind v4 facts taken from tailwindcss.com/docs/theme and /docs/dark-mode (consulted 2026-11-08). Source errors corrected, not copied: the semantic tokens pointed at `var(--color-*)` that the token object never emitted, and the dark theme had no mechanism (no `data-theme`, no media query). Added from the official docs: `@theme`, `@theme inline`, `@custom-variant dark`."
license: "MIT (wshobson/agents); Tailwind documentation facts, no text copied"
reviewed: 2026-11-18
remove-when: "a screenshot pair (light and dark) and a grep for literal colours in component CSS show no difference against the generic role, or the factory stops generating styled UIs"
proof: "grep finds no hex or rgb literal in component CSS; screenshots of both themes after a reload; the contrast of each text/surface pair checked in both themes"
labels: design-system
---

## Three tiers, one direction

- Primitive tokens are the raw scale (`--blue-600: #2563eb`). Semantic tokens say what a value
  is FOR (`--color-primary: var(--blue-600)`, `--color-surface`, `--color-text`). Component
  tokens are scoped to the component (`.btn { --btn-bg: var(--color-primary); }`).
- A component references semantic or component tokens, never a primitive and never a literal
  colour, size or shadow. Name by role, not appearance: `--color-text-muted`, not `--gray-500`.
- A rule elsewhere that only asks for "colour from tokens in `:root`" is met by these tiers, not
  replaced by them: `var(--gray-900)` in a component rule is still a primitive leak, and every
  component you touch declares its own `--<component>-*` tokens pointing at the semantic ones.
  A literal colour found in a component moves to the semantic token of its role (a new one if
  none fits), never to the nearest palette step.
- A token must exist as a real CSS custom property. A token object in JS that nothing writes
  to `:root` makes every `var(--x)` resolve to nothing, silently; emit the CSS from the one
  source (Style Dictionary or a script). Renaming a semantic token is a breaking change.

## Dark theme

- Dark redefines the SEMANTIC tokens only, under `[data-theme="dark"]`; primitives and
  components stay untouched. It is a re-chosen palette, not an inversion: recheck every
  text/surface pair at 4.5:1 in both themes.
- Follow the system until the person chooses: `@media (prefers-color-scheme: dark)` on
  `:root:not([data-theme="light"])`, plus the explicit attribute for the toggle (light, dark,
  system), saved in `localStorage`.
- Declare `color-scheme: light dark` on `:root` (and `dark` in the dark block): without it form
  controls, scrollbars and the default canvas stay light.
- Set the attribute with a small blocking inline script in `<head>`, before the stylesheet
  paints, reading `localStorage` and `matchMedia`; a deferred script causes a flash of the wrong
  theme.

## Tailwind v4

- Tokens live in a top-level `@theme { --color-primary: ...; }` (never inside a selector or media
  query). The namespaces `--color-*`, `--font-*`, `--radius-*`, `--breakpoint-*` generate the
  utilities (`bg-primary`) and are emitted as CSS variables; only the used ones, unless
  `@theme static`. `--color-*: initial` clears the default palette.
- A theme value that references another variable (`--color-surface: var(--surface)`) belongs in
  `@theme inline`, so the utility inlines the `var()` where it is used; without `inline` it
  resolves where the theme variable is defined and can come out wrong. Define the per-theme
  values in `:root` / `[data-theme="dark"]` and map them with `@theme inline`: no `dark:` prefixes.
- Manual dark variant: `@custom-variant dark (&:where([data-theme=dark], [data-theme=dark] *));`.
  The default `dark:` follows `prefers-color-scheme` only.
