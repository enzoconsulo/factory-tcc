# Factory — a multi-agent software factory

Final-year thesis (TCC) project. The system takes a project request in natural language and
builds it end to end: agents plan, implement, verify and review the work, each with limited
authority. Governance is enforced by the structure of the program, not by instructions in the
prompt:

| Rule | Where it lives |
|---|---|
| Never write outside the project | the file tools refuse the path; the agent's shell runs sandboxed |
| At most three attempts | a counter in the database that agents cannot change |
| Whoever builds does not approve | the reviewer gets no write tool |
| Never exceed the budget | work that does not fit the ceiling never starts |

## Como acompanhar este repositório (TCC)

O desenvolvimento segue o plano em cascata: **cada etapa é uma branch**, criada a partir da
anterior, com um commit por entrega. No dia da apresentação de cada etapa, a branch dela entra
na `main`.

| Branch | Etapa | Entrega |
|---|---|---|
| `etapa/e1-planejamento` | E1 · Planejamento e arquitetura | requisitos, arquitetura, tarefas, critérios |
| `etapa/e2-fundacao` | E2 · Fundação do sistema | testes sem internet e sem cota |
| `etapa/e3-agente` | E3 · O agente e as ferramentas | agente real resolve tarefa real, com custo gravado |
| `etapa/e4-linha-de-producao` | E4 · Linha de produção de tarefas | reprovada de propósito, refeita e concluída |
| `etapa/e5-paralelismo` | E5 · Paralelismo e tolerância a falhas | três em paralelo; matar uma não derruba as outras |
| `etapa/e6-memoria` | E6 · Memória do projeto | o agente cita a decisão anterior |
| `etapa/e7-painel` | E7 · Painel e automação | projeto inteiro acompanhado na tela |

- Planejamento: [`docs/planejamento/`](docs/planejamento/) — requisitos, arquitetura, critérios, projetos de teste.
- Tarefas (estilo Jira, PT e EN): [`docs/tasks/pt/`](docs/tasks/pt/README.md) · [`docs/tasks/en/`](docs/tasks/en/README.md).
- Relatório de cada etapa (Word): [`docs/etapas/`](docs/etapas/).

## Stack

- Elixir 1.19 / Erlang/OTP 28, Phoenix 1.8 + LiveView (board and console)
- PostgreSQL 18 with pgvector (state, cost accounting, hybrid memory search)
- Oban (durable queue in the same database), Req (HTTP adapters)
- Model providers: provider CLI (default), token API, and a deterministic fake for tests

## Running

### From scratch (Windows)

Double-click `START.bat` (or run `.\start.ps1`). It checks Elixir, git, PostgreSQL, Ollama and
the Claude Code CLI, starts the database and Ollama if they are down, runs `mix setup` the
first time (afterwards only the migrations), starts the server as the node `factory` with the
real provider (`FACTORY_PROVIDER=claude_cli`) and opens the board in the browser. It is safe
to run again: it only redoes what is missing.

| Option | Effect |
|---|---|
| `-FakeProvider` | nothing is sent to Claude; good for trying the UI |
| `-Port <n>` | HTTP port (default 4000) |
| `-NoBrowser` | does not open the browser |

`FACTORY_PG_BIN` and `FACTORY_PG_DATA` point to the PostgreSQL binaries (default
`C:\pgsql\18\bin`) and data directory (default `C:\pgsql\data`).

### By hand

Requires PostgreSQL on `127.0.0.1:5432`. The `pg_dump`/`pg_restore` location is set with
`FACTORY_PG_BIN` (default `C:/pgsql/18/bin`).

```
mix setup          # dependencies, database and assets
mix phx.server     # http://localhost:4000  (/board, /projects/new, /console)
```

The project page runs the factory: the board in columns, the autopilot (enable it with a
spend cap and a maximum number of rounds; it shows what was used and why it stopped) and the
pause/resume control for the queues. `/projects/new` creates and plans a project from a
request. Without `FACTORY_PROVIDER=claude_cli` the provider is the fake one.

## Verifying

```
mix factory.ci          # every stage in _management/ci.json
mix factory.ci --fast   # skips Dialyzer
```

Stages run in order and the first failure stops the rest: format, compile (warnings as
errors), strict Credo, tests, Dialyzer and the isolated backup/restore cycle
(`mix test.backup`). The suite runs offline: every HTTP request raises, and the configured
provider and embedder are fakes.

## Milestones

| Stage | Proof |
|---|---|
| E2 | `mix test test/factory/milestone_e2_test.exs` — the suite runs with no network, quota or API key |
| E3 | `mix run priv/probes/milestone_e3_agent.exs` — a real agent solves a real task; one usage row per turn (uses quota) |
| E4 | `mix test test/factory/milestone_e4_test.exs` — six states, rejected on purpose, reworked on a stronger model, done |
| E5 | `mix test test/factory/milestone_e5_test.exs` — three agents in flight; killing one does not affect the others |
| E6 | `mix test test/factory/memory/` — history ingestion, hybrid search, cited context, evaluation (end-to-end milestone pending) |
| E7 | `mix phx.server` → `/board` and `/console`; `test/factory_web/` and `test/factory/autopilot/` (whole-project milestone pending) |

## Other tasks

- `mix factory.plan "<request>" --project <name>` — turn a request into tasks
- `mix factory.backup` / `mix factory.restore --latest` — database dump and restore
- `mix factory.map` — generate the dense project index
- `mix factory.syntax <file>` — check a file's syntax without running it
