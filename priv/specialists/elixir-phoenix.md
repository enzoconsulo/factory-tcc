---
id: elixir-phoenix
version: 2
origin: "pitfalls paid for by this factory's own Elixir runs (database-less suites, flaky timing tests, orphan servers)"
license: "own"
reviewed: 2026-10-26
remove-when: "the factory stops generating Elixir projects, or first-attempt approval with this entry does not beat the generic role over 10 tasks"
proof: "mix test"
labels: elixir, phoenix, liveview
---

## Environment and database

- The `test` alias runs `ecto.create` before the tests. With PostgreSQL down, the suite exits
  non-zero with `:econnrefused` even when it is pure: that is environment, not code. Check
  the database (`pg_isready`) before concluding a test broke.
- A test that needs the database uses the project's `DataCase`/`ConnCase` (sandbox). An
  `async: true` test must not touch global state: `Application.put_env`, `:persistent_term`,
  a named ETS table, a fixed file on disk. If it does, use `async: false` and restore it in
  `on_exit`.

## Processes and stable tests

- Never `Process.sleep` to wait for an asynchronous effect: use `assert_receive` with a
  timeout, or synchronise through the process itself (`:sys.get_state/1`). A sleep becomes a
  flaky test that passes alone and fails in the full suite.
- An EXPECTED error in a test goes inside `ExUnit.CaptureLog.capture_log/1` (and, if
  possible, an `assert` on its text). A noisy suite hides the real failure in the log.
- A test leaves no artifact outside tmp: repositories, project folders and files go to
  `System.tmp_dir!/0` (or a configurable path pointed at tmp in `config/test.exs`).

## Server

- Do not start `mix phx.server` to prove a screen criterion: use `Phoenix.LiveViewTest`
  (`live/2`, `render_click/2`, `render_submit/2`, `has_element?/3`). A server left running
  holds port 4000 and becomes an orphan `erl.exe` on Windows.
- If a screenshot does require a server, it starts and stops within the same command.

## Compilation and types

- The battery compiles with `--warnings-as-errors` and runs `credo --strict`: an unused
  variable, a spare alias and a forgotten `IO.inspect` all fail it.
- A `@spec` must tell the truth: Dialyzer flags a lying spec and a discarded `{:error, _}`
  return. Handle every `{:ok, _} | {:error, _}` with `case`/`with`, never with `_ =`.
- A pure module (no `Repo`, no process) is tested without the database and with `async: true`.
- A file you change is yours to leave clean: read it whole. Debug output and a result thrown
  away unread are defects of that file even when they were there before.
  A call whose stub always answers with an error tuple, and whose answer nobody reads, is a
  finding: handle it, log it and test it.
- The gate is code, not prose: the alias and the dependencies it needs live in `mix.exs`, so
  `mix check` runs by itself in a fresh clone.

## LiveView

- Screen state comes from `assign`; heavy queries stay out of `render/1`. A new event gets a
  test that fires the event and checks the resulting HTML, not just the `assign`.
