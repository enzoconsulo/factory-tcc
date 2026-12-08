# Rules of the interface gate (FAB-404.10)

Read by people choosing `config :factory, :interface_gate, blocking: [...]`; the code does not
parse this file. The detector half is `npx --yes impeccable@4.9.2 detect --list-rules --json`,
recorded on 2026-11-16 (62 rules: 2 `error`, 44 `warning`, 16 `advisory`). Update it together with the
pinned version in `Factory.InterfaceGate.Detector`.

## The default blocking list, and why

- The three rules of the rendered page (`priv/interface_gate/check.mjs`): `overflow-x`,
  `overlap` and `empty-area` (this one blocks only above 50% empty; 35% to 50% is a warning).
  They are layout defects a user hits, measured on the page itself: a task at 1280x800 and 390x844; a milestone and a corrective at the roteiro widths, 900 px high.
  The fourth rule of the page, `clipped-text`, is not in the list: a warning until it is measured.
- From the detector, the rules of severity `error` only: `script-error` (the page throws on
  load) and `content-hidden-at-rest` (content invisible until an animation that may never
  run). Both are broken pages, not taste.
- Every `warning` and `advisory` stays a warning: most of them are taste (`cream-palette`,
  `overused-font`, `hard-offset-shadow`...) that an approved direction may choose on
  purpose, and the 16/11 test showed them in EVERY generation, the approved one included. They
  are listed in the cycle report, never block. A project that wants one to block adds it to the
  list; a project whose approved direction uses a blocking one writes the exception in
  `_management/interface-gate.json` with its reason.

## The rendered page (check.mjs)

| rule | severity | what |
|---|---|---|
| `overflow-x` | error | the page scrolls sideways at the viewport |
| `overlap` | error | a control (`a`, `button`, `input`, `select`, `[role=button]`) covers text or another control that is neither its ancestor nor its descendant |
| `empty-area` | error above 50%, warning from 35% to 50% | a top-level block (at least a quarter of the viewport) is that empty (on a page that fits the screen, rows with nothing do not count towards the error: they only warn); a block out of the flow (`position` `absolute` or `fixed`) that paints nothing is skipped |
| `clipped-text` | warning (not in the default list until it is measured) | a line of text is cut 8px or more on the right by an ancestor with `overflow-x` `hidden` or `clip` (the nearest or one further up), or by the viewport's edge on a page that does not scroll sideways; not when the nearest ancestor that clips sideways scrolls (`auto`, `scroll`), not with `text-overflow: ellipsis`, not for text wholly out of sight; one finding per ancestor that cuts |
| `font-outside-contract` | error (default list) | only when the page is checked with the `DESIGN.md` families (the milestone passes them; the conception and the task gate do not): visible text whose computed `font-family` starts with a name that is not in the contract, or is listed but not available (a canvas measure equals the fallback's); one finding per page and viewport with the count and up to 3 examples |

## The detector (impeccable 4.9.2)

| rule | category | severity | name |
|---|---|---|---|
| `side-tab` | slop | warning | Side-tab accent border |
| `border-accent-on-rounded` | slop | warning | Border accent on rounded element |
| `overused-font` | slop | warning | Overused font |
| `flat-type-hierarchy` | slop | warning | Flat type hierarchy |
| `gradient-text` | slop | warning | Gradient text |
| `ai-color-palette` | slop | warning | AI color palette |
| `cream-palette` | slop | warning | Cream / beige palette |
| `nested-cards` | slop | warning | Nested cards |
| `monotonous-spacing` | slop | warning | Monotonous spacing |
| `bounce-easing` | slop | advisory | Bounce or elastic easing |
| `pulsing-dot` | slop | warning | Pulsing status dot |
| `blinking-cursor` | slop | advisory | Decorative blinking cursor |
| `shape-assembled-illustration` | slop | advisory | Shape-assembled illustration |
| `organic-clip-path` | quality | warning | Organic contour drawn as clip-path |
| `buried-raster` | quality | warning | Raster buried under a wash or opacity |
| `hard-offset-shadow` | quality | advisory | Hard offset shadow |
| `dark-glow` | slop | warning | Glowing shadow accents |
| `radial-halo` | slop | warning | Radial-gradient background halo |
| `radial-spotlight-glow` | slop | warning | Decorative radial spotlight glow |
| `marquee` | slop | warning | Auto-scrolling marquee |
| `icon-tile-stack` | slop | warning | Icon tile stacked above heading |
| `italic-serif-display` | slop | warning | Italic serif display headline |
| `hero-eyebrow-chip` | slop | warning | Hero eyebrow / pill chip |
| `kicker-above-heading` | slop | warning | Kicker / eyebrow label above heading |
| `numbered-section-labels` | slop | advisory | Tiny numbered section labels |
| `em-dash-overuse` | slop | advisory | Em-dash overuse |
| `marketing-buzzword` | slop | warning | Marketing buzzword |
| `aphoristic-cadence` | slop | warning | Aphoristic-cadence copy |
| `oversized-h1` | slop | warning | Oversized hero headline |
| `extreme-negative-tracking` | slop | warning | Crushed letter spacing |
| `broken-image` | quality | warning | Broken or placeholder image |
| `script-error` **(blocks)** | quality | error | Uncaught script error on load |
| `content-hidden-at-rest` **(blocks)** | quality | error | Content invisible at rest |
| `edge-flush-cards` | quality | warning | Cards flush against the scroller edge |
| `text-occlusion` | quality | warning | Text occluded by an overlapping element |
| `first-viewport-column-overflow` | quality | warning | One column stretches the first viewport |
| `gray-on-color` | quality | warning | Gray text on colored background |
| `low-contrast` | quality | warning | Low contrast text |
| `line-length` | quality | warning | Line length too long |
| `cramped-padding` | quality | warning | Cramped padding |
| `body-text-viewport-edge` | quality | warning | Body text touching viewport edge |
| `tight-leading` | quality | warning | Tight line height |
| `skipped-heading` | quality | warning | Skipped heading level |
| `heading-rhythm` | quality | warning | Heading crowded against the previous block |
| `justified-text` | quality | warning | Justified text |
| `straggler` | quality | advisory | Straggler |
| `unbalanced-heading` | quality | advisory | Unbalanced heading |
| `tiny-text` | quality | warning | Tiny body text |
| `undersized-ui-text` | quality | warning | Undersized functional text |
| `all-caps-body` | quality | warning | All-caps body text |
| `wide-tracking` | quality | warning | Wide letter spacing on body text |
| `text-overflow` | quality | warning | Content overflowing its container |
| `repeated-container-text` | quality | warning | Same text repeated inside one container |
| `clipped-overflow-container` | quality | advisory | Positioned child clipped by overflow container |
| `design-system-font` | quality | warning | Font outside DESIGN.md |
| `design-system-color` | quality | advisory | Color outside DESIGN.md |
| `design-system-radius` | quality | advisory | Radius outside DESIGN.md |
| `design-system-font-size` | quality | advisory | Font size outside DESIGN.md |
| `gpt-thin-border-wide-shadow` | slop | advisory | Hairline border with wide shadow |
| `repeating-stripes-gradient` | slop | advisory | Repeating-gradient stripes |
| `codex-grid-background` | slop | advisory | Decorative grid-line background |
| `theater-slop-phrase` | slop | advisory | Theater framing copy |
