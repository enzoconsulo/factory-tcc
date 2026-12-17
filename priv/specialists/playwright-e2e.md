---
id: playwright-e2e
version: 2
origin: "github.com/microsoft/playwright docs/src/best-practices-js.md (Apache-2.0, last commit of the file fe5a1c6, 2026-04-15); official pages playwright.dev/docs best-practices, emulation, accessibility-testing (consulted 2026-11-07); earlier v1 sources: affaan-m/everything-claude-code skills/e2e-testing/SKILL.md @b38be6a7 (MIT) and playwright.dev/docs test-assertions, network, test-webserver, trace-viewer, test-retries, videos."
license: "Apache-2.0 (Playwright documentation); MIT (everything-claude-code)"
reviewed: 2026-11-07
remove-when: "no active project uses Playwright for E2E, or the per-version metric shows no gain over 10 tasks"
proof: "npx playwright test"
labels: playwright
---

## Locators and assertions

- Prefer user-facing locators: `getByRole('button', { name: 'Save' })`, `getByLabel`,
  `getByText`. CSS/XPath tied to DOM structure (`.card > div:nth-child(2)`) breaks on any
  markup refactor.
- Async `expect(locator).toHaveCount(n)`, `toBeVisible()`, `toContainText()` retry until the
  timeout. `expect(await locator.count()).toBe(n)` or `expect(await x.isVisible()).toBe(true)`
  evaluates ONCE, so it fails or passes by chance. Always `await expect(locator)...`.
- Avoid `page.waitForTimeout(ms)`: a fixed time has no relation to the condition. Wait for a
  named condition (visible locator, URL, response).
- `waitForLoadState('networkidle')` hangs in an app with polling, websocket or analytics.
  Wait for the specific element or the action's response.
- `page.waitForResponse(pattern)` must be REGISTERED before the triggering action: store the
  promise, run the click/fill, then await it — or `Promise.all([page.waitForResponse(...),
  locator.click()])`. Registering after the action races the response.

## Isolation and third parties

- Each test is completely isolated: it creates its own state and does not depend on another
  test or on order. Shared setup goes in `beforeEach` (or a setup project for a login).
- Test only what you control. For a third-party API, intercept with `page.route(url,
  route => route.fulfill({ json }))` BEFORE `page.goto()`, instead of calling the real service.

## Runner configuration

- Mobile: add a project to `projects` with `use: { ...devices['iPhone 13'] }` (import
  `devices` from `@playwright/test`); the descriptor sets viewport, user agent and touch.
- `trace: 'on-first-retry'` records a trace only for the failed, rerun test. `retries` marks a
  pass on the second attempt as `flaky`; many `flaky` means an uncorrected timing bug.
- `webServer.reuseExistingServer: true` reuses a server already answering at `url`; with
  `false`, something already listening there is a configuration error.
- Video is `use.video` (`'retain-on-failure'`), not a `videosPath`. `browser.startTracing()`
  is Chromium-only CDP; in a test use the `trace` option.

## Accessibility

- `@axe-core/playwright`: `const results = await new AxeBuilder({ page }).analyze();
  expect(results.violations).toEqual([])`, run after the page reaches the state under test.
  Automated scans find only part of the problems: they do not replace manual review.
