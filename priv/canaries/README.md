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
| `react-typescript` | `react-typescript` | team activity feed |
| `python-fastapi` | `python-fastapi` | members API |
| `python-fastapi` | `python-fastapi-2` (`--dir`) | tool library API |
| `python-pytest` | `python-pytest` | test suite for a CSV report CLI |
| `node-core` | `node-core` | uptime watcher (CommonJS + jest starter to bring to ESM + node:test) |
| `sql-ecto` | `sql-ecto` | gym member desk (deployed migrations, memberships, monthly report) |
| `elixir-phoenix` | `elixir-phoenix` | test suite for a pantry stock app (flaky tests, LiveView page) |

Every seed has a neutral client request (`goal`), 1-2 visible checks and 8-10 hidden, static,
deterministic checks under `hidden/_canary/`. Run a hidden check by hand from a copy of a seed
with `hidden/_canary` copied next to it (`node _canary/check.mjs <name>` or
`python _canary/check.py <name>`).
