# Builder canary seeds

One mini-project per catalog entry, run with `mix factory.canary <entry> [--dir <seed>] --n N`.
`mix factory.canary <entry>` uses `priv/canaries/<entry>` when it exists; a second seed for the
same entry is chosen with `--dir`.

| Entry | Seed directory | Domain |
|---|---|---|
| `a11y-wcag` | `a11y-wcag` | clinic booking form |
| `a11y-wcag` | `a11y-wcag-2` (`--dir`) | food bank donation form |
| `playwright-e2e` | `playwright-e2e` | showcase page |
| `playwright-e2e` | `playwright-e2e-2` (`--dir`) | storefront page |
| `interface` | `interface` | shipments admin page |
| `motion-ui` | `motion-ui` | tool library catalogue page in plain HTML, CSS and JavaScript (an account menu and a filters panel that pop in and out through the `hidden` attribute, hover rules outside any media query; asked only to give both motion as they open and close; seven hidden checks over the CSS the page loads and the Escape branch of the script: both fade, the exit leaves with ease-in and faster than the entry, one custom curve read through `var()` and no `linear`, reduced motion that drops the movement and keeps the fade, every `:hover` under `(hover: hover)`, Escape closes without the animation. Calibrated out because the arm without the entry passed them 3 of 3: no `transition: all`, no layout property, durations within 100-300 ms, `transform-origin` at the trigger, transitions rather than `@keyframes`) |
| `seo-conversion` | `seo-conversion` | pottery shop built as a static site in plain Node (`node build.mjs` from the studio's data export; the agency's head tags with a relative canonical, a square `og:image`, a `summary` card, a brand `h1` in the header, a hand-written JSON-LD with an invented `aggregateRating`, a fixed `InStock` and a product name with a quote in it, a "Loved by 1,000+ customers" badge, the about text and the product text as meta descriptions, a relative sitemap that lists the checkout, an account-first checkout; asked to make the shop found and bought; seven hidden checks over the built HTML: title of at most 60 and unique, description of 140-160 and unique on the home, product and shipping pages, a description written for the page (not cut, not copied), the 1200x630 `og:image` with its size, and three guards the card names that the arm without the entry passed every time (one `h1`, `lang`, canonical and the four preview tags; a `Product` JSON-LD that parses with the price, currency and stock of the data; no rating, count, badge or scarcity the data does not hold). Calibrated out because the arm without the entry passed them every time: the sitemap and robots, `summary_large_image` alone, `BreadcrumbList` and `Organization`, price and policies next to the buy button, the guest checkout) |
| `react-typescript` | `react-typescript` | team activity feed |
| `python-fastapi` | `python-fastapi` | members API |
| `python-fastapi` | `python-fastapi-2` (`--dir`) | tool library API |
| `python-pytest` | `python-pytest` | test suite for a CSV report CLI |
| `node-core` | `node-core` | uptime watcher (CommonJS + jest starter to bring to ESM + node:test) |
| `node-core` | `node-core-2` (`--dir`) | library lending desk (CommonJS + express + mocha starter) |
| `sql-ecto` | `sql-ecto` | gym member desk (deployed migrations, memberships, monthly report) |
| `sql-ecto` | `sql-ecto-2` (`--dir`) | clinic reception desk (deployed migrations, durations with a check constraint, double-booking index, waitlist, reschedule, doctor report) |
| `elixir-phoenix` | `elixir-phoenix` | test suite for a pantry stock app (flaky tests, LiveView page) |
| `elixir-phoenix` | `elixir-phoenix-2` (`--dir`) | test suite for a volunteer shift board (flaky tests, a lying spec, an unread stub error, a weak `mix check`) |
| `docker-compose` | `docker-compose` | ticket queue API and worker to containerise (half-patched multi-stage Dockerfile, unpinned images, local `.env*` files to keep out) |
| `security-audit` | `security-audit` | audit report over a recipe-sharing Flask API (five real flaws, eight look-alikes: guarded admin routes, a whitelisted ORDER BY, a server-only pickle, an old pinned dependency, a validated sink, a constant spawn, dead code, fake keys) |
| `security-audit` | `security-audit-2` (`--dir`) | audit report over a repair-cafe booking Flask API (five real flaws: a SQL injection, an unchecked cancel, a photo path traversal, a YAML loader on a request body, a session key in the config module; eight look-alikes: a guarded coordinator blueprint, a whitelisted ORDER BY, a YAML file shipped with the app, a constant spawn, dead code, fake keys, a validated handle, an old Pillow used only offline) |
| `python-pptx` | `python-pptx` | residents' assembly deck generator (title slide on a blank layout only, with a chart image and a README note to add) |
| `python-pptx` | `python-pptx-2` (`--dir`) | food bank volunteer training deck (title slide on a blank layout with a hard-coded colour, a picture section to put in a picture placeholder, trainer notes and a README note to add) |
| `document` | `document` | cooperative report generator in python-docx (title and one paragraph only, to finish and verify) |
| `document` | `document-2` (`--dir`) | coworking welcome manual in python-docx (title and first section only, faked headings and typed bullets to replace, numbered steps, a rates table, an annex and a seal to add) |
| `go-core` | `go-core` | tool-lending desk package on Go 1.22 (a book path rebuilt from t.TempDir() on every call, a Tally that gains a lock under value receivers, a generated file to keep out of the coverage number, an env-var test beside t.Parallel, a Makefile to build) |
| `go-core` | `go-core-2` (`--dir`) | food bank volunteer roster package on Go 1.22 (a roster file path rebuilt from t.TempDir() on every call, a Headcount that gains a lock under value receivers, a generated zones_gen.go to keep out of a coverage target of 85%, an env-var test beside t.Parallel, a Makefile with a `verify` gate, and a benchmark that must use the b.N loop because go.mod says 1.22) |
| `rust-core` | `rust-core` | bill-splitting library (a Tokio clock whose test-util belongs on the dev-dependency, a benchmark with constant inputs, a gate whose test step must keep the doctests, elapsed time on the paused clock) |
| `rust-core` | `rust-core-2` (`--dir`) | community seed swap library (envelopes that lose the remainder, a poll loop on a 500 ms Tokio sleep, a Criterion bench with `harness = false`, a gate whose clippy skips `tests/` and whose test step must keep the doctest, a `--fail-under-lines` coverage target, `should_panic` with `expected`) |
| `api-design` | `api-design` | room desk HTTP API in plain Node (bookings to build beside a legacy rooms module that pages by offset, answers 403 for another owner, reads the owner from the query and sends `{error}` bodies; `readJson` throws on a bad body) |
| `api-design` | `api-design-2` (`--dir`) | community fridge volunteer HTTP API in plain Node (restocks to build beside a legacy fridges module that pages by offset and answers 403 for another steward; the same eight behaviours as the room desk API in another domain, with new names and new check wording) |
| `web-security-owasp` | `web-security-owasp` | garden club members site in plain Node (sign-in, member pages at `/members/<id>` with bio and avatar upload over legacy helpers: a salted SHA, `Math.random` session ids, a cookie with `HttpOnly` only, an upload that writes the client file name, a page helper that writes its title raw, a 500 handler that prints the stack; checks the entry teaches and a plain builder tends to miss: SameSite=Lax for links from e-mails, writes to the session member, 404 not 403, escaped names and titles, no stack in a response, nosniff, frame-ancestors and HSTS, a login log without secrets) |
| `web-security-owasp` | `web-security-owasp-2` (`--dir`) | block party dish board in plain Node (sign-in, a dish board with note, delete and photo upload over a done neighbour directory that answers 403 and legacy helpers: a salted SHA-1 password, a clock-and-`Math.random` session id, a signing secret with a `|| "dev"` fallback, an `==` signature compare, an upload that writes the client file name, an inline `<style>` page helper; nine hidden checks, the entry's other lessons: secret from the environment, scrypt with `timingSafeEqual`, CSPRNG ids, sign-out that destroys the session, separate per-address and per-account failure counters, a capped and signature-checked upload, no client file name in the stored path, a CSP with no unsafe-inline, 404 not 403) |
| `design-system` | `design-system` | plant swap board in HTML and CSS (a dark theme and a badge over a palette of primitives used straight from the components, with literal colours left in them) |
| `design-system` | `design-system-2` (`--dir`) | community kitchen shift page in HTML and CSS (a dark theme and a sign-up label to add over a palette of slate, blue and orange steps used straight from the components, with literal colours left in them; the same behaviours as the plant swap board, different domain, names and check wording) |
| `postgres-performance` | `postgres-performance` | pottery studio on Node and PostgreSQL (a 30-million-row `pieces` table written to all day: a required member with backfill, firing slots with foreign keys, an offset-paged legacy list to replace by a keyset, a kiln queue with a slow SMS call, a board that loops one query per member, a migration runner that wraps every file in a transaction) |
| `postgres-performance` | `postgres-performance-2` (`--dir`) | farmers market till on Node and PostgreSQL (an 80-million-row `receipts` table written to all day: a stall reference with backfill from `stall_code`, receipt lines with a foreign key, an offset-paged legacy history to replace by a keyset, a nightly report on stall + status + a date range, a legacy loop of one query per stall, a migration runner that wraps every file in a transaction; nine hidden checks, no queue claim and no column types: the entry's other lessons) |
| `expo-react-native` | `expo-react-native` | bike repair co-op app in Expo Router (a legacy home screen and a reused row in `src/app` with `SafeAreaView`, literal colours, `Platform.OS` and `Dimensions.get`; a `getJson` that never reads `response.ok`; a token kept in AsyncStorage; sign-in, list, detail and a form to build; seven hidden checks on the items a plain builder tends to miss: removed core modules and safe area, routes only in `src/app`, `process.env.EXPO_OS`, `useWindowDimensions`, deleting the old row route, a failed refresh that keeps the list, loading before empty) |
| `web-performance` | `web-performance` | ferry line site in plain HTML, CSS and JavaScript with a Node server, asked for a fares page (harbour photo on top, a heading in a new display face, a filtered list of 2,400 sailings from a new `GET /api/fares`, rows highlighted at the sticky header) beside legacy pages that park the hero in `data-src`, use blocking script tags, a font with no `font-display` and a preload without `crossorigin`, one `max-age` for everything and no compression, a list rebuilt with `innerHTML +=` and a scroll handler that reads layout; twelve hidden checks on the new page, the new font face, the new script and `server.js` (the legacy pages and scripts are not judged) |
| `ci-github-actions` | `ci-github-actions` | parcel-locker service with a new `packages/sdk` workspace: asked to run its tests and upload coverage to Codecov in `ci.yml`, to add a tag-triggered `publish-sdk.yml` and to label SDK pull requests in `triage.yml`, over legacy workflows with no permissions, `[push, pull_request]`, Node 16 and 18, `npm install`, a tag-pinned third-party action, and a `pull_request_target` triage that checks out the PR head and pastes the title into `run:`; eleven hidden checks on the three workflows the feature touches (`deploy.yml` is left alone): the feature itself, permissions, SHAs that `docs/PINS.md` lists, no injection, no privileged checkout, concurrency for CI and for the publish, timeouts, `npm ci` with a cache, filtered push, supported Node; `docs/PINS.md` holds the reviewed commit SHAs because nothing can be fetched |
| `observability-logs` | `observability-logs` | bike rental API in plain Node, asked for `POST /rentals/:id/return` over a legacy that logs sentences with the e-mail and card token (`log(message)`, `console.error(err)`), counts requests by raw URL with an average in milliseconds and calls the payments service with no trace hand-off; nine hidden checks on the new code (the four legacy lines are tolerated verbatim): the route itself, one JSON logger, a failed settlement logged as error fields, no e-mail in the return log, `trace_id`/`span_id` from request-scoped context, a validated inbound `traceparent`, the settlement call forwarding it with a new span id, the template as the metric label, Prometheus names for the new metrics |
| `market-feasibility` | `market-feasibility` | planner arm (no seed): weekly vegetable boxes for a small town, with a client who has not talked to customers yet; the plan must test the riskiest assumption first (`riskiest_first`: a validation task with no dependencies that half of the build tasks wait for), carry a go/no-go number in a validation criterion (`assumption_threshold`), name the alternatives, the price, a pilot and evidence |
| `data-analysis` | `data-analysis` | corner shop weekly revenue report in pandas (a legacy `report.py` that reads `zip` as an integer, merges on a customer id repeated in the export, parses mixed UTC offsets without `utc=True`, fills a missing amount with 0, drops customers with an empty region in `groupby`, assigns through a chained index and truncates the y axis; ten hidden checks) |
| `deck-design` | `deck-design` | bus line quarterly review deck in python-pptx (a legacy generator with 11 pt grey text on white, a pale yellow accent from the data, three font families, nine points on one slide, topic titles, no notes and no alt text; nine hidden checks on the design, not on the library calls) |
| `cli-design` | `cli-design` | nursery stock desk in plain Node (asked for `plant restock <id> --qty <n>` and `plant low [--below <n>]` beside a legacy CLI that prints errors to stdout and exits 0, mixes a `Loaded N plants` notice into the `--json` output, and has `--dry-run` only on `remove`; eight hidden checks that RUN `bin/nursery.js` on a temporary stock file and read the exit code and the stream: restock result on stdout, unknown id exits 1-125 with stdout empty, usage errors exit 2 or 64 and differ from the unknown-id code, `--dry-run` writes nothing, `low --json` is one JSON array, `low` prints only plant lines, legacy commands intact, `--help` lists both) |
| `legacy-change-safety` | `legacy-change-safety` | nursery order desk in plain Node (asked to take a customer's first and last name separately beside a legacy that stores one name string and has side consumers that read it by string: a CSV export with a header and a config, a notify template and a bookkeeper's ledger script that must stay untouched; nine hidden checks that run the code on a temporary data file: the new fields, the CLI flags and the `list` format, old orders not rewritten, the export header keeping its first columns with new ones only after, the export values for old and new orders, the ledger totalling old and new orders of one person, the ready message for both shapes, no debug output, the tests) |
| `smallest-change` | `node-core` (`--dir`) | uptime watcher (the node-core seed and its hidden checks: the role entry is measured on a builder task it was not written for, so a drop in hidden checks shows a cut too far) |

Every seed has a neutral client request (`goal`), 1-2 visible checks and 7-11 hidden, static,
deterministic checks under `hidden/_canary/`. Run a hidden check by hand from a copy of a seed
with `hidden/_canary` copied next to it (`node _canary/check.mjs <name>` or
`python _canary/check.py <name>`).

The artifact seeds (`security-audit`, `python-pptx`, `document`, `docker-compose`) are measured
on what the builder writes, never on running it: the checks read the report, the generator
source or the Dockerfile/compose text, so they need no Docker daemon, LibreOffice or
python-docx/pptx in the environment. `security-audit` is the one that does not build code: the
agent writes `AUDIT.md` (its only area) and the checks score which real flaws it cites with
`file:line` and which look-alikes (dead code, fake keys, a sink already validated, a constant
spawn) it wrongly lists as findings.

The `go-core` and `rust-core` seeds are static too: the checks read go.mod, Cargo.toml, the Makefile
and the sources, so they need neither a Go nor a Rust toolchain. The builder is measured on what it
writes (a gate with `-race -count`, a `harness = false` bench), never on running it.

The `api-design`, `web-security-owasp` and `design-system` (both seeds) are static as well: the checks read the
JavaScript sources (`api-design`, `web-security-owasp`) or the CSS and HTML (`design-system`), so no server
is started and no browser is needed. Each seed carries a legacy that looks right and pulls toward the
wrong path (an offset-paged list and a 403, a salted SHA and a bare cookie, a palette used directly from the
components); the checks measure the specific items the entry teaches. Overlay proofs (a bad and a good
solution) were run by hand before each check was trusted.

The `postgres-performance`, `expo-react-native` and `rust-core-2` seeds are static too. `postgres-performance`
reads the new `migrations/*.sql` (everything but `001_init.sql`) and the JavaScript under `src/` and `scripts/`
(minus the legacy modules), so it needs no database; `expo-react-native` reads the TypeScript under `src/` (minus
the legacy home screen and its row) and needs no bundler or phone; `rust-core-2` reads Cargo.toml, the Makefile
and the Rust files and needs no toolchain. In each, the builder can only write the files listed in `areas`.
Overlay proofs (a bad and a good solution, plus single-fault mutants) were run by hand before each check was trusted.

The `web-performance`, `ci-github-actions` and `observability-logs` seeds are static too: the checks read the HTML, CSS
and JavaScript plus `server.js` (`web-performance`), the text of `.github/workflows/*.yml` (`ci-github-actions`, no YAML
parser and nothing is run) or the JavaScript under `src/` (`observability-logs`). Overlay proofs were run by hand
before each check was trusted: a complete good solution, single-fault mutants (each must turn exactly its check red)
and alternative correct forms (each must stay green), e.g. `aspect-ratio` instead of width and height attributes,
`max-age=0, must-revalidate` instead of `no-cache`, a per-job `permissions` block, a `[\da-f]` trace-id pattern.

The `data-analysis` and `deck-design` seeds are static as well: the checks read the Python sources (and `requirements.txt`),
so neither pandas, matplotlib nor python-pptx needs to be installed. `deck-design` resolves `Pt(size)` through module
constants, parameter defaults and call sites before judging a font size, and ties a chunking limit to the code that
slices the points. `market-feasibility` runs on the planner arm: `Factory.Canary.Planner` scores the plan with
`riskiest_first` and `assumption_threshold` (both unit-tested with a right and a wrong plan). Overlay proofs for the two
builder seeds (a complete good solution, single-fault mutants that must turn exactly their check red, and alternative
correct forms that must stay green) were run by hand before each check was trusted.
