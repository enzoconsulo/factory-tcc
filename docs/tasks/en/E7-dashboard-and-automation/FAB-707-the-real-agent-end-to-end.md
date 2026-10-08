# FAB-707 · The real agent end to end

> ✅ Done · Stage **E7 — Dashboard and automation** · Package Integração · Story

## The idea

Bring the pieces together on the real path: the queue takes the task, builds the message with the role's doctrine, hands out tools bound to the areas, starts the agent and applies the role's gate to the result.

## Overview

```mermaid
flowchart LR
  J["job na fila"] --> M["monta a mensagem<br/>ferramentas · doutrina<br/>índice · tarefa"]
  M --> T["ferramentas presas<br/>às áreas"]
  T --> L["agente real<br/>sob supervisor"]
  L --> G{"portão do papel"}
  G --> S["novo estado<br/>+ custo gravado"]
```

## What was done

Wires every piece into the real path: the agent's dispatch is now assembled from the task and each role's written doctrine (builder, verifier, reviewer), and the queue starts the real agent with its tools, records the result and applies the gates. Includes `mix factory.syntax`, which checks an Elixir file's syntax without running it.

## Why it exists

Closes the loop end to end: without this integration each mechanism worked in isolation in tests, but no real agent went through all of them.

## How it was built

- `Factory.Dispatch.build/4` assembles the four prefix bands (tools, doctrine, index, task) from the real task
- Role doctrines in `priv/doctrine/builder.md`, `verifier.md` and `reviewer.md`
- `Factory.Agents.Tools.build/4` binds each catalog name to the real function, bound to the task root and areas
- `Factory.Queue.Worker.perform/1` starts `Agents.Loop` under the supervisor and judges by role; a quota hit puts the same job back in the queue without spending an attempt
- Known limit: the dispatch appends the memory block to the text, but the queue builds the message from the bands only — the block does not reach the agent (this is what holds the E6 milestone)
- Known, declared risk: the `run` tool can call `git` directly, bypassing the area-scoped commit

**Example:** `mix factory.syntax priv/probes/confinement_cli.exs` confirms that a probe which would spend quota at least parses, without running it.

## Acceptance criteria

- [x] Builder, verifier and reviewer each have a doctrine
- [x] The queue dispatches the real agent and stores the result
- [x] Syntax check without executing the file

## How to verify

```bash
mix test test/factory/dispatch_test.exs
mix test test/factory/agents/tools_test.exs
mix test test/mix/syntax_test.exs
mix test test/factory/queue/worker_test.exs
```

## Where it lives in the code

`Factory.Dispatch` · `Factory.Agents.Tools` · `Factory.Queue.Worker` · `Mix.Tasks.Factory.Syntax`

## Commits

- feat(agents): bind each role's catalog to the real tools, confined to the task areas (FAB-707)
- feat(dispatch): assemble the agent's initial message from the four prompt bands and memory (FAB-707)
- feat(queue): run the real agent with its role doctrine, dispatch prefix and tools (FAB-707)
- feat(mix): add mix factory.syntax and list the E7 checks in the README (FAB-707)
