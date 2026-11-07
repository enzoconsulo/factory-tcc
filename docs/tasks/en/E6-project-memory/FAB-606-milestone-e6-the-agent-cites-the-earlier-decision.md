# FAB-606 · MILESTONE E6 — the agent cites the earlier decision

> ⛔ Blocked · Stage **E6 — Project memory** · Package Milestone · Milestone · R7

## The idea

Watch a real agent cite the earlier decision with the right source. The pieces exist and are tested and memory now reaches the agent's message; what is missing is watching a real agent cite the decision.

## Overview

```mermaid
flowchart LR
  H["history"] --> I["ingestion"] --> S["search"] --> K["block with source"]
  K -. "wiring missing" .-> A["real agent's message"]
```

## What was done

Stage 6 milestone, NOT YET ACHIEVED (blocked): the memory pieces exist and are tested and memory reaches the real agent's message, but no real agent has been observed citing an earlier decision.

## Why it exists

It would prove R7 with the real model. It stays open because the observation with the real model has not been made.

## How it was built

- In E6, no dispatch code calls memory, and ingestion is not triggered on its own
- In E7, `Factory.Dispatch.build/4` appends the block to the prefix text (`prefix.text`)
- `Factory.Queue.Worker` now sends `Dispatch.build(...).text`, the full text with memory (since FAB-707.3), and a test proves the retrieved source reaches the provider's message
- Still missing: nothing in the queue triggers ingestion on its own, and a real agent has to run a task whose answer is in an earlier decision and cite it with its source
- No files have been delivered for this milestone

## Acceptance criteria

- [ ] A real agent cites the decision with its source
- [ ] Pending: the real observation (a real agent citing the earlier decision) and ingestion triggered by the queue

## Where it lives in the code

`Factory.Memory.Context` · `Factory.Queue.Worker` · `Factory.Dispatch (E7)`
