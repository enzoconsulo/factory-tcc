---
id: playwright-e2e
version: 1
origin: "affaan-m/everything-claude-code skills/e2e-testing/SKILL.md @b38be6a7 (MIT), plus the official Playwright documentation (playwright.dev/docs, consulted 2026-11-03: test-assertions, api/class-page, network, test-webserver, trace-viewer, api/class-browser, test-retries, test-configuration, videos, test-parameterize). The exact role of `webServer.command` when `baseURL`/`BASE_URL` points to a remote server is not confirmed on those pages — left out."
license: "MIT (everything-claude-code); public Playwright documentation"
reviewed: 2026-11-03
remove-when: "no active project uses Playwright for E2E, or the per-version metric shows no gain over 10 tasks"
proof: "npx playwright test"
labels: playwright
---

## Waits and retrying assertions

- `expect(locator).toHaveCount(n)`, `toBeVisible()`, `toContainText()` and the other async
  `expect(locator)` assertions retry automatically until the condition holds or the timeout
  runs out. `expect(await locator.count()).toBe(n)` evaluates the value ONCE, before the
  `expect` — if the DOM has not settled yet, the test fails or passes by chance. Always
  prefer the async form over the synchronous one.
- Avoid `page.waitForTimeout(ms)`: a fixed time has no relation to when the condition
  becomes true — too short on a loaded CI, or a waste in every test. Wait for a named
  condition (network response, visible locator, URL).
- `waitForLoadState('networkidle')` as a generic "the page is done" wait is fragile in an
  app with polling, websocket or background analytics: the network never goes idle, and the
  test hangs until the timeout. Wait for the specific element or the action's response.
- `page.waitForResponse(pattern)` must be REGISTERED before the action that triggers the
  response: store the promise first, only then run the click/fill, and await the promise
  afterwards — or use `Promise.all([page.waitForResponse(...), locator.click()])`. Calling
  `waitForResponse` AFTER `fill()`/`click()` may register the wait once the response has
  already passed, and the test hangs until the timeout from a race it created itself.

## Runner configuration

- `trace: 'on-first-retry'` in `use` records a trace only for the test that failed and was
  rerun — failure evidence without the cost of recording every green run.
- `retries` reruns a failed test; if it passes on the second attempt, the report marks that
  test as `flaky`, never as plain `passed`. `retries` unblocks CI, it does not erase the
  instability: a high `flaky` count is an uncorrected timing bug.
- `webServer.reuseExistingServer: true` reuses a server already responding at the configured
  `url` and only runs `command` when nothing listens there; with `false`, something already
  listening at that `url` is a configuration error, not a valid server.

## Tracing and video — the right API

- `browser.startTracing()`/`stopTracing()` control Chromium's low-level tracing (CDP),
  specific to that engine — it is not Playwright Test's multi-browser trace recording. For
  a trace in a test, use the config's `trace` option (above) or, outside the test runner,
  `context.tracing.start()`/`stop()`.
- There is no `videosPath` option inside `use`. The correct name is `video`
  (`'retain-on-failure'`, `'on'`, `'off'`, or an object with `mode`/`size`); the file lands
  in `outputDir` (default `test-results`), next to the screenshot and trace.

## Organization

- Page Object Model groups selector and action per screen — a selector changes once, in the
  page object, instead of in every test.
- `test.describe` + `beforeEach` sets up the initial state without repeating navigation; a
  test that depends on the order of another test is a defect, not a shortcut.
