---
id: node-core
version: 1
origin: "official Node.js documentation (consulted 2026-10-29), plus cross-cutting themes from affaan-m/everything-claude-code rules/typescript/ (MIT) and PatrickJS/awesome-cursorrules (CC0)"
license: "public Node.js documentation; cross-cutting themes MIT (everything-claude-code) and CC0 (awesome-cursorrules)"
reviewed: 2026-10-29
remove-when: "no active project uses plain Node, or the per-version metric shows no gain over 10 tasks"
proof: "node --test"
labels: node, node-test
---

## ESM and modules

- `package.json` with `"type": "module"`. Always import with the file extension
  (`./util.js`, never `./util`); without it the Node resolver fails, unlike a bundler,
  which tolerates it.
- Prefer a native module (`node:fs`, `node:path`, `node:http`, `node:crypto`,
  `node:test`) over an external dependency. A dependency only enters when the native
  module does not cover the need.

## Tests

- `node:test` with `node:assert/strict`, never Vitest/Jest: the factory runs with
  `node --test`, with no framework to install. `describe`/`it`/`test`, `t.mock` for
  doubles, `--test-concurrency` when cases touch the same port/file.
- A test that starts `node:http`/`ws` uses port `0` (the OS picks a free one) and closes
  the server at the end (`server.close()`, awaited) — a server left running leaks its
  port between cases and hangs the next suite.
- A network call in a test (or in production) takes `AbortSignal.timeout(ms)`; without a
  limit, a slow network hangs the whole suite until the runner times out.
- `_management/` (the factory's) goes in `.prettierignore` and in the `ignores` of
  `eslint.config.js`, or a project-wide format check fails on files no task may touch.

## CLI and process

- `process.exitCode = N` instead of `process.exit(N)`: `exit()` cuts off `stdout`/`stderr`
  still in flight (pipe buffer), and the written output ends up incomplete. Set the code
  and let the process end on its own.
- A CLI reads `process.argv.slice(2)` for args and `process.stdin` (or `readline`) for
  interactive input; validate both with the same non-zero exit code on error.
- `scripts.start` in `package.json` must point to the module that ACTUALLY starts the
  service, not one that only exports functions without calling anything — measured in
  xadrez-2: `npm start` pointed to a module with no startup effect, and the criterion
  "runs with `npm start`" passed vacuously.

## Server and real time

- `node:http` for plain HTTP; `ws` (minimal dependency, no framework) when the project
  needs WebSocket. Neither calls for Express/Fastify by default — add one only if the
  project already has enough routes to justify it.
- Catch `SIGINT`/`SIGTERM`, close the server and open connections before letting the
  process die; without that, the process is orphaned on Windows (an ownerless `node.exe`)
  after the test or the interactive session.
