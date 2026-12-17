# FAB-708 · MILESTONE E7 — a whole project, no intervention, followed on screen

> ✅ Done · Stage **E7 — Dashboard and automation** · Package Milestone · Milestone · R8

## The idea

The thesis's final proof: a whole test project, from request to delivery, driven by the autopilot under a spending cap, with a single human input (the request).

## Overview

```mermaid
flowchart LR
  P["request"] --> PL["plan and tasks"]
  PL --> A["autopilot<br/>two brakes"]
  A --> R["rounds<br/>real agent + gates"]
  R --> E["delivery"]
  R -. "followed live" .-> T["board and console"]
```

## What was done

Stage 7 milestone, ACHIEVED on the real path (`FACTORY_PROVIDER=claude_cli`, sonnet in every role). The only human input was the request: "A small Python command-line unit converter (length, mass, temperature) with tests: `convert 10 km mi` prints the result; unknown units give a clear error." `mix factory.plan` created the project and 8 tasks (T-001 to T-008); the autopilot (cap US$ 5, up to 25 rounds) ran 8 rounds with no intervention and stopped by itself with `no_ready_task`. All 8 tasks were approved on the first attempt (no blocked, no replanned), each by the builder, the verifier (with the generated suite as an `[implicit]` criterion) and the reviewer.

- Commits in the generated project, one per task: `T-001: Project foundation and ci.json`, `T-002: Error types`, `T-006: Result formatting`, `T-003: Unit registry for length and mass`, `T-004: Linear conversion (length and mass)`, `T-005: Temperature conversion`, `T-007: CLI: convert VALUE FROM TO`, `T-008: README and full-suite check`, on top of the initial `chore: project unit-converter-5 created`
- `git status` clean at the end
- `uv run pytest`: 85 passed
- `uv run convert 10 km mi` prints `6.213712`; `uv run convert 3 foo mi` prints `error: unknown unit 'foo'; supported units: C, F, K, cm, ft, g, in, kg, km, lb, m, mg, mi, mm, oz, t, yd` and exits 1
- Cost measured by the system itself (planning included): US$ 1.12; wall clock 485 s

## Why it proves R8

The system drove a real project from request to delivery on its own, under a spending cap and rules that live in the code, leaving every task committed and the working tree clean.

## How it was built

- `mix factory.plan` creates the tasks → autopilot (`Factory.Autopilot.Server`) chains rounds
- Followed on `FactoryWeb.BoardLive` and `FactoryWeb.ConsoleLive`, with the cap in `Factory.Autopilot.Decision`
- The state-change and turn events are wired, so the screen follows live
- The autopilot and Stop/Resume components are mounted on the project page

## Acceptance criteria

- [x] Test project completed with no intervention
- [x] Every task committed, working tree clean, generated suite green

## Where it lives in the code

`Factory.Autopilot.Server` · `Factory.Autopilot.Decision` · `FactoryWeb.BoardLive` · `FactoryWeb.ConsoleLive` · `Mix.Tasks.Factory.Plan`
