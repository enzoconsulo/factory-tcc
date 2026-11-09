---
id: web-performance
version: 1
origin: "distilled from addyosmani/web-quality-skills skills/performance/SKILL.md @afa8da942115f2961fdbfa80807ea0b232ff6c00 (MIT); thresholds and loading rules checked against web.dev (Core Web Vitals, Optimize LCP, content-visibility, INP) and MDN rel=preload, consulted 2026-11-09. Dropped as dated or doubtful, not copied: decoding=sync on the LCP image, format('woff2-variations'), deferring CSS with a preload and an onload swap, per-method lodash imports as the tree-shaking rule, AVIF/WebP adoption percentages, 'Baseline 2026' claims, byte budgets presented as limits, and the Chrome DevTools MCP workflow."
license: "MIT (web-quality-skills); web.dev and MDN facts, no text copied"
reviewed: 2026-11-09
remove-when: "a trace of the built page shows no difference in LCP discovery, layout shift, font loading and cache headers against the generic role, or the factory stops generating web pages"
proof: "the page's HTML shows the LCP image as a real img with fetchpriority high and no lazy; curl -I shows immutable on hashed files and no-cache on HTML; a trace or Lighthouse run before and after"
labels: web-performance
---

## Measure first

- Core Web Vitals are "good" at the 75th percentile of real visits: LCP at most 2.5 s, INP at
  most 200 ms, CLS at most 0.1. FID is retired. A lab trace explains a cause; it does not
  replace field data. With no runnable page, call findings hypotheses and name the command
  that would confirm each.

## LCP

- Never lazy-load the LCP image: `loading="lazy"` on it always adds load delay. Give the one
  or two likely LCP images `fetchpriority="high"`; more than that cancels the effect. Native
  lazy loading is for images below the fold.
- The LCP resource must be discoverable in the initial HTML: an `<img src>` or `srcset` in the
  markup. An image set by script, parked in `data-src` and swapped by an observer, or present
  only as a CSS `background-image` is found late. If it cannot move into the markup, preload it
  (`<link rel="preload" as="image" fetchpriority="high">`). Preload only what a trace shows is
  found late: each preload competes for bandwidth.
- Ideal split of LCP: about 40% first byte, under 10% load delay, about 40% load duration,
  under 10% render delay. A slow LCP is usually server or discovery, not image bytes.

## Layout shift

- Every `<img>`, `<video>` and iframe carries `width` and `height` (or CSS `aspect-ratio`), so
  its box exists before its bytes.
- `srcset` with width descriptors needs `sizes`; without it the browser assumes `100vw` and
  fetches the largest candidate.

## Fonts

- Every `@font-face` sets `font-display` (`swap` for body text, `optional` when a late swap
  would shift layout); the default hides text. Ship WOFF2.
- A font preload needs `crossorigin` even from the same origin. Without it the preload is not
  reused and the font downloads twice.

## Scripts and interaction

- A classic `<script src>` blocks parsing: use `defer` (order kept) or `async` (independent,
  like analytics); `type="module"` defers by itself. Split by route with `import()`.
- A task over 50 ms delays the next tap. Chunk long loops and yield to the main thread
  (`scheduler.yield()` where it exists, else `setTimeout`); animate with `requestAnimationFrame`
  or CSS transforms, never `setInterval`; do not alternate layout reads (`offsetHeight`,
  `getBoundingClientRect`) and style writes per scroll event: use `IntersectionObserver`.
- Long lists: `content-visibility: auto` on each row WITH `contain-intrinsic-size` (otherwise
  rows are 0 px tall and the scrollbar jumps), or virtualise.

## Delivery

- Hashed build files: `Cache-Control: public, max-age=31536000, immutable`. HTML keeps its name,
  so `no-cache`: a long max-age on HTML pins visitors to old asset names.
- Compress text (Brotli, else gzip) and send `Vary: Accept-Encoding`, or a shared cache hands
  compressed bytes to a client that did not ask.
