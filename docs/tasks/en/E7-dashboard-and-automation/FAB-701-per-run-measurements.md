# FAB-701 · Per-run measurements

> ✅ Done · Stage **E7 — Dashboard and automation** · Package 7.1 · Story

## The idea

The engine announces what it does through named events, and whoever needs to know — the screen, the autopilot — listens, without the engine knowing who is listening.

## Overview

```mermaid
flowchart LR
  F["queue<br/>dispatch start and end"] --> T{{"telemetry<br/>a single handler"}}
  Q["quota<br/>wall and rearm"] --> T
  T --> P["PubSub"]
  P --> B["board"]
  P --> C["console"]
  P --> A["autopilot"]
```

## What was done

Creates the engine's event bus: start and stop of each dispatch, each turn (tokens and cost), task state changes and quota hit/rearm. Anyone interested listens to these events (screens, autopilot) without touching the engine.

## Why it exists

Accounting does not depend on someone remembering to record it, and the UI reads exactly the events the engine produces.

## How it was built

- `Factory.Events` emits through `:telemetry.execute/3` (`dispatch_start/1`, `dispatch_turn/2`, `dispatch_stop/1`, `task_transition/1`, `quota_hit/1`, `quota_rearm/0`)
- `Factory.Telemetry.attach/0`, called at application boot, attaches a single handler that forwards each event to Phoenix.PubSub
- Subscribers use `Factory.Events.subscribe/0`
- On the real path dispatch start/stop (queue) and quota hit/rearm (quota) are already emitted. The turn event is emitted by `Factory.Agents.Loop` on every turn, and the state-change event by `Factory.Tasks.Transition` (`apply/3`, `Worker.dispatch/3` and the planner call `Transition.announce/1` only after the transaction commits, so a rollback emits nothing); the Stop button still emits its own

**Example:** at the end of each dispatch the queue publishes `[:factory, :dispatch, :stop]` with the number of turns and the spend; that event is what makes the autopilot start the next round.

## Acceptance criteria

- [x] Every dispatch emits start and end with its cost
- [x] The screen reads the same events as the engine

## How to verify

```bash
mix test test/factory/events_test.exs
```

## Where it lives in the code

`Factory.Events` · `Factory.Telemetry`

## Commits

- feat(events): add the event bus forwarded from telemetry to PubSub (FAB-701)
- feat(events): emit dispatch start/stop and quota hit/rearm on the bus (FAB-701)
