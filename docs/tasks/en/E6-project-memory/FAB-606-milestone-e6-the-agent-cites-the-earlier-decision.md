# FAB-606 · MILESTONE E6 — the agent cites the earlier decision

> ✅ Done · Stage **E6 — Project memory** · Package Milestone · Milestone · R7

## The idea

Watch a real agent cite the earlier decision with the right source: the project's memory is fed by the queue, retrieved into the next dispatch, and the agent follows it instead of deciding again.

## Overview

```mermaid
flowchart LR
  H["task T-001 completes"] --> I["ingestion (FAB-602.1)"] --> S["search"] --> K["block with source"] --> A["real agent's message"]
```

## What was done

Stage 6 milestone, ACHIEVED on the real path. A small project had a decision recorded in task T-001 ("dates are stored as ISO-8601 strings"). T-001 completed through the queue, which ingested the project's history files with the local embedder (Ollama, `embeddinggemma`). A later task, T-002 ("Add a due date to todo items"), never mentioned the format; it was dispatched to a real agent (`FACTORY_PROVIDER=claude_cli`, sonnet). The agent wrote in `NOTES.md`: "It is stored as an ISO-8601 date string (`YYYY-MM-DD`), never as a timestamp or a locale format", with the example `"due_date": "2026-11-06"`, and added: "Earlier decision followed: dates are stored as ISO-8601 strings. Decided in T-001 (`_management/tasks/T-001-storage-format.md`, section "Decision")".

## Why it proves R7

The agent followed the earlier decision and cited its source instead of deciding again, using only what the queue ingested and retrieved.

## How it was built

- FAB-602.1: `Factory.Memory.Feed`, called by `Factory.Queue.Worker` when a task completes, ingests `_management/tasks/*.md`, `GUIDE.md`, `DECISIONS.md` and `PROGRESS.md` (incremental by chunk hash)
- `Factory.Dispatch.build/4` appends the retrieved block (with each chunk's source) after the cached prefix, and `Factory.Queue.Worker` sends that full text
- Observation: T-001 reviewed and completed through `Worker.execute/2` (scripted reviewer), T-002 built by the real agent through the same function

## Acceptance criteria

- [x] A real agent cites the decision with its source
- [x] Ingestion triggered by the queue

## Where it lives in the code

`Factory.Memory.Feed` · `Factory.Memory.Context` · `Factory.Queue.Worker` · `Factory.Dispatch (E7)`
