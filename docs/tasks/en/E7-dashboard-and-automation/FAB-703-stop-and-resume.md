# FAB-703 · Stop and resume

> ✅ Done · Stage **E7 — Dashboard and automation** · Package 7.3 · Story

## The idea

Interrupting an agent must not cost work or punish the task: stop kills only that process and spends no cycle; resume keeps what was done and puts the task back in the queue.

## Overview

```mermaid
flowchart LR
  S["Stop"] --> C{"confirmed?"}
  C -- "yes" --> K["ends only the task's<br/>process"]
  K --> N["attempts unchanged"]
  R["Resume"] --> W["commits the partial work<br/>in the areas"]
  W --> Q["back to the queue"]
```

## What was done

Creates the UI component with a task's Stop and Resume buttons. Stop kills only that task's supervised process; Resume returns it to the queue, first committing the partial work done in its areas. The component is mounted on the board (`FactoryWeb.BoardLive`).

## Why it exists

Gives human control without losing work and without penalising the task: an operator stop never spends a cycle.

## How it was built

- `FactoryWeb.Components.Controls` composes two already-tested mechanisms
- Stop = `Factory.Agents.Supervisor.stop_agent/1` + an event with reason `:stopped_by_operator`, without going through `Transition`
- Resume = `Factory.Recovery.reconcile/1` scoped to ONE task
- Stop asks for confirmation (`request_stop` → `confirm_stop`)
- It is mounted on the project board (`board_live.ex`), so the buttons appear on the cards of tasks in flight

**Example:** stopping task 7 leaves tasks 5 and 6 untouched, and task 7's attempts counter stays the same.

## Acceptance criteria

- [x] Stopping ends only the chosen process
- [x] A stopped task can be resumed

## How to verify

```bash
mix test test/factory_web/controls_test.exs
```

## Where it lives in the code

`FactoryWeb.Components.Controls` · `Factory.Agents.Supervisor` · `Factory.Recovery`

## Commits

- feat(web): add stop and resume controls for a single task (FAB-703)
