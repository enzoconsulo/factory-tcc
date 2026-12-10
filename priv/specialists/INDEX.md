# Curated specialist catalog

One row per entry. The planner reads ONLY this index to compose the team (one catalog base
plus at most 2 complements, plus whatever is specific to the project). The whole entry goes
into the dispatch of whoever uses it, not into the planner's.

Rules of an entry (checked by format, not by goodwill):

- frontmatter with `id`, `version`, `origin`, `license`, `reviewed`, `remove-when`, `proof` and `labels` (comma-separated `[a-z0-9-]+` terms, the same vocabulary as the stack: `react`, `elixir`, `node`...; the dispatch injects the entry when a label matches the project stack);
- a body of 200-450 words of PURE DOMAIN: pitfalls, invariants, the command that proves it.
  No process, mandatory checklist, commit, status or persona ("you are an expert in X" is
  not content);
- a new technology enters as a new entry, never as an edit to the factory core.

| id | when to use | proof |
|---|---|---|
| `elixir-phoenix` | Elixir/Phoenix/LiveView project | `mix test` |
| `sql-ecto` | schema, migration, query or transaction with Ecto/Postgres | `mix ecto.migrate && mix test` |
| `react-typescript` | React front end with TypeScript | `npm test` and `npx tsc --noEmit` |
| `interface` | any screen, the floor under the project's `DESIGN.md`: tokens, contrast, control and data states, forms, touch, 390 and 1280 widths, refused template looks | screenshot + contrast check |
| `visual-craft` | any web, phone or desktop screen, how far to take it: one signature element, depth, data drawn as shapes, motion, idle and empty states finished | capture the screen at its widths and read it beside its sketch |
| `interface-mobile` | screen of a phone app (any stack): 44 pt / 48 dp targets, safe area, thumb reach, system font scaling, keyboard over fields, virtualized lists, themes, accessible names | read the source for target sizes, safe area and accessible names; the screen at 320-430 wide and 200% text |
| `interface-desktop` | window of a desktop app (any stack): resizing with a minimum size, keyboard reach, platform shortcuts in the menu, off-thread work, unsaved-change prompt, pointer density | the window resized to its minimum; one full flow by keyboard only; closing with a change asks first |
| `interface-terminal` | terminal output or full-screen view: 80 columns, 16 ANSI colours by role, `NO_COLOR` and pipes give plain text, display-width alignment, progress on stderr, terminal restored on exit | `COLUMNS=80` output under 80 columns; `NO_COLOR=1` and a redirected run hold no escape byte |
| `security-audit` | phase-milestone security audit: finder and refuter over the code of a finished phase | the report lists `file:line` and the entry point of each surviving finding |
| `node-core` | CLI, HTTP/WebSocket server or script in plain Node | `node --test` |
| `python-pytest` | any Python project with tests in pytest | `uv run pytest` |
| `python-pptx` | generation of a `.pptx` presentation with python-pptx | the deck generator run with the project's verifier |
| `document` | generation of a `.docx` text document (python-docx) and derived `.md`/`.pdf` | the generator run with the verifier that rereads the `.docx` |
| `python-fastapi` | Python API with FastAPI + pydantic v2 + SQLAlchemy async | `uv run pytest` |
| `go-core` | Go project (tests, toolchain, concurrency) | `go test ./...` and `go vet ./...` |
| `rust-core` | Rust project (test organization, clippy, coverage, benchmark, async) | `cargo test` and `cargo clippy --all-targets -- -D warnings` |
| `playwright-e2e` | E2E test with Playwright (waits, retries, trace, `webServer`) | `npx playwright test` |
| `docker-compose` | Dockerfile and Docker Compose: multi-stage build, non-root user, `.dockerignore`, service readiness | `docker compose config` and `docker build` |
| `a11y-wcag` | WCAG 2.2 AA accessibility of forms, dialogs and pointer targets (`.tsx`, `.css`, `.html`) | `npx @axe-core/cli <url>` with zero violations + keyboard pass |
| `product-capability` | planner: capability contract before the task list (invariants, trust boundaries, lifecycle, open questions) | each invariant has a criterion that tries to break it and expects refusal |
| `requirements-stories` | planner: job stories and acceptance criteria that become `verificar:` commands | each criterion names a value and a command that turns red without the feature |
| `user-personas` | planner: behavioural personas and flows that precede every UI task | persona task is an ancestor of every UI task |
| `api-design` | HTTP/REST API routes and controllers: status codes, problem+json errors, keyset cursors, 404 for foreign resources, 429 with Retry-After | a request per rule answers the status and header the entry names |
| `web-security-owasp` | code that handles auth, sessions, uploads or user HTML, structured by the OWASP Top 10:2025 | `curl -i` shows the cookie flags and CSP; a forged id answers 404 |
| `design-system` | design tokens (primitive, semantic, component), light/dark theme, Tailwind v4 `@theme` | no literal colour in component CSS; screenshots of both themes |
| `postgres-performance` | SQL migrations and queries on PostgreSQL: foreign-key indexes, keyset paging, `CREATE INDEX CONCURRENTLY`, `NOT VALID` constraints, batched backfill | `EXPLAIN (ANALYZE, BUFFERS)` shows an index scan; a migration on a table with rows does not lock out writes |
| `expo-react-native` | Expo (React Native) app: Expo Router routes, four-state data screens, native UI libraries, theme tokens | `npx expo-doctor` and `npx tsc --noEmit`; the app opens in Expo Go with each screen showing its loading, error and empty state |
| `web-performance` | web page or build config: LCP image discovery and priority, layout shift, fonts, script loading, cache headers, compression | the HTML shows a real `img` with `fetchpriority=high` and no lazy; `curl -I` shows `immutable` on hashed files and `no-cache` on HTML |
| `ci-github-actions` | GitHub Actions workflows: least-privilege token, SHA-pinned actions, no script injection, OIDC, concurrency, timeouts | `actionlint` reports nothing; third-party `uses:` are 40-hex SHAs; no static cloud keys |
| `observability-logs` | service logging and telemetry: JSON log lines, W3C `traceparent` correlation, redaction, bounded metric labels | one request with a `traceparent` header: every log line carries its `trace_id`, the outbound call forwards it, `/metrics` labels use the route template |
| `market-feasibility` | planner: is it worth building and what could fail, decided before the task list (fact vs inference, alternatives, risky assumptions, cheapest test with a go/no-go number) | the plan has a root validation task with a numeric threshold and every build task depends on it |
| `data-analysis` | pandas analysis or notebook: dtypes on read, time zones, missing values, joins that duplicate rows, `groupby` pitfalls, honest charts, reproducible runs | the script run twice writes the same output; totals reconcile with the raw file; a duplicated lookup key stops the run |
| `deck-design` | design of a `.pptx` deck (beside `python-pptx`): one idea per slide, at most 6 bullets, font floor, contrast ratio, notes for the speaker, alt text | the verifier fails a slide with more than 6 bullets, a font under 18 pt or contrast under 4.5:1; every slide has notes |
| `cli-design` | adding a subcommand or flag to an existing command-line tool: naming beside the legacy, stdout for data and stderr for diagnostics, exit codes, secrets by file, additive changes | the new subcommand run with stdout and stderr split: only data on stdout, distinct non-zero codes for bad usage and for failure |
| `motion-ui` | interface motion in components and stylesheets (`.tsx`, `.jsx`, `.css`): only transform and opacity, durations and curves, origin at the trigger, hover and reduced-motion guards | grep the CSS: no `transition: all`, every duration at most 300 ms, a `prefers-reduced-motion` block, `:hover` only under `(hover: hover)` |
| `seo-conversion` | public page that must be found and sell (home, product, checkout): title and description lengths, one `h1`, canonical, link preview, `Product` JSON-LD, buy box, guest checkout, no invented proof | build and read the HTML: title at most 60, description 140-160, one `h1`, the four preview tags, `ld+json` that parses with `offers.price`; no rating the data does not hold |
| `legacy-change-safety` | builder: changing a field or format in a legacy codebase with side consumers (export, script, template): find readers by name, add never rename, keep old data, pin behaviour first | grep the old field name over the whole repo and show every hit handled; a test pinned before the change passes after; an old data file is read and left byte for byte unchanged |
| `smallest-change` | builder: smallest change meeting the criteria; reuse what the code map shows; no single-use abstraction, option or compatibility layer; delete what it orphans; keep error handling, validation, required tests | `git diff --stat` lists only files the criteria reach; the task's criteria and tests pass |
