# Task board

**English** · [Português (BR)](../pt/README.md)

Each task is one package of the development plan. Below is a summary of every task; click a key for the details.

## Overview

| Stage | Stage goal | Progress |
|---|---|---|
| **E1** Planning and architecture | Requirements, architecture, tasks, performance criteria and test projects approved. | 🟩🟩🟩🟩🟩🟩🟩🟩⬜⬜ 4/5 |
| **E2** System foundation | The test suite runs with no network access and without consuming the model service. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 5/5 |
| **E3** The agent and its tools | An agent solves a real task with its cost recorded, and switching providers does not touch the core. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 6/6 |
| **E4** Task production line | A task goes through the six states, is rejected on purpose, is reworked and completes. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 8/8 |
| **E5** Parallelism and fault tolerance | Three tasks in parallel; killing one midway does not affect the others, and it returns to the queue. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 6/6 |
| **E6** Project memory | The agent cites the earlier decision, with the right source, instead of deciding again. | 🟩🟩🟩🟩🟩🟩🟩🟩⬜⬜ 5/6 |
| **E7** Dashboard and automation | A whole project followed on screen, from request to delivery, with live cost. | 🟩🟩🟩🟩🟩🟩🟩🟩🟩⬜ 7/8 |

## E1 — Planning and architecture

**Stage goal:** Requirements, architecture, tasks, performance criteria and test projects approved.  
**Progress:** 🟩🟩🟩🟩🟩🟩🟩🟩⬜⬜ 4/5

| Key | Title | What it did | Status |
|---|---|---|---|
| [FAB-101](E1-planning-and-architecture/FAB-101-gather-requirements-r1r15.md) | **Gather requirements R1–R15** | Define what the system must do (R1–R8) and under which constraints (R9–R15), each with an owning stage and a way to verify it. | ✅ Done |
| [FAB-102](E1-planning-and-architecture/FAB-102-study-the-state-of-the-art.md) | **Study the state of the art** | Compare existing multi-agent systems and show where governance-by-structure is original. | ✅ Done |
| [FAB-103](E1-planning-and-architecture/FAB-103-design-the-architecture.md) | **Design the architecture** | Four layers, the six task states, the two gates and the failure-response ladder; pick the stack (Elixir/OTP). | ✅ Done |
| [FAB-104](E1-planning-and-architecture/FAB-104-break-down-the-work-and-define-performance-criteri.md) | **Break down the work and define performance criteria** | Split E2–E7 into tasks with executable acceptance criteria and fix the 8 performance criteria used in validation. | ✅ Done |
| [FAB-105](E1-planning-and-architecture/FAB-105-define-the-five-test-projects.md) | **Define the five test projects** | Choose five real requests, of different sizes and domains, that validation (E8–E10) will run with no intervention. | 🔄 In progress |
| [FAB-105.1](E1-planning-and-architecture/FAB-105.1-realistic-app-as-a-sixth-test-project.md) | **↳ Realistic scheduling app as a sixth test project** | Plus of FAB-105: Plus: besides the five test projects, a professional-size scheduling app (web + mobile), with sign-in, data and simulated payment, runs in validation. | ✅ Done |

## E2 — System foundation

**Stage goal:** The test suite runs with no network access and without consuming the model service.  
**Progress:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 5/5

| Key | Title | What it did | Status |
|---|---|---|---|
| [FAB-201](E2-system-foundation/FAB-201-set-up-the-environment-and-one-command-verificatio.md) | **Set up the environment and one-command verification** | Phoenix project with formatting, warning-free compile, strict Credo, tests and Dialyzer chained in `mix factory.ci`. | ✅ Done |
| [FAB-201.1](E2-system-foundation/FAB-201.1-one-command-to-start-the-local-database.md) | **↳ One command to start the local database** | Subtask of FAB-201: `mix factory.db` creates, starts, stops and checks the local PostgreSQL cluster, so the system runs from this repository alone. | ✅ Done |
| [FAB-202](E2-system-foundation/FAB-202-create-the-database-and-cost-accounting.md) | **Create the database and cost accounting** | Schema for projects, tasks, cycles, dispatches and usage; cost counted in two units (quota and dollars). | ✅ Done |
| [FAB-203](E2-system-foundation/FAB-203-create-model-and-search-boundaries-with-test-doubl.md) | **Create model and search boundaries, with test doubles** | Behaviours for the agent runner and for the embedding generator, each with a fake adapter used by the tests. | ✅ Done |
| [FAB-204](E2-system-foundation/FAB-204-database-backup.md) | **Database backup** | `mix factory.backup` and `mix factory.restore`, with the round trip proven in its own verification stage. | ✅ Done |
| [FAB-205](E2-system-foundation/FAB-205-milestone-e2-the-suite-runs-offline-and-without-qu.md) | **MILESTONE E2 — the suite runs offline and without quota** | Permanent test that fails on any network traffic, loaded HTTP client or access key in the environment. | ✅ Done |

## E3 — The agent and its tools

**Stage goal:** An agent solves a real task with its cost recorded, and switching providers does not touch the core.  
**Progress:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 6/6

| Key | Title | What it did | Status |
|---|---|---|---|
| [FAB-301](E3-the-agent-and-its-tools/FAB-301-file-and-command-tools.md) | **File and command tools** | Read, list, search, write and edit files; run a command with a deadline, killing the whole process tree. | ✅ Done |
| [FAB-302](E3-the-agent-and-its-tools/FAB-302-confinement-no-agent-writes-outside-the-project.md) | **Confinement: no agent writes outside the project** | Every tool resolves the real path and rejects absolute paths, `..`, links, junctions, UNC and devices; the agent's shell runs sandboxed. | ✅ Done |
| [FAB-303](E3-the-agent-and-its-tools/FAB-303-project-summary-to-guide-the-agent.md) | **Project summary to guide the agent** | Dense index generated from the code (tree + signatures) and a stable prompt prefix with cache breakpoints. | ✅ Done |
| [FAB-304](E3-the-agent-and-its-tools/FAB-304-the-agent-as-a-supervised-process-with-a-call-limi.md) | **The agent as a supervised process, with a call limit** | Tool-use loop as an OTP process; per-role call ceiling enforced by the system, not requested in the prompt. | ✅ Done |
| [FAB-305](E3-the-agent-and-its-tools/FAB-305-provider-adapters-with-control-measured-first.md) | **Provider adapters, with control measured first** | Two adapters behind the same boundary: the provider CLI (subscription) and the token API. CLI governance was measured before deciding. | ✅ Done |
| [FAB-305.1](E3-the-agent-and-its-tools/FAB-305.1-factory-tools-served-to-the-cli-judged-before-they-run.md) | **↳ The factory's tools served to the CLI, judged before they run** | Plus of FAB-305: Plus: in the CLI adapter, reading, writing, editing and reporting go through the factory's own tools (over MCP); a refusal reaches the agent as an error and the action cap holds inside the session. | ✅ Done |
| [FAB-305.2](E3-the-agent-and-its-tools/FAB-305.2-long-name-root-and-measured-action-cap.md) | **↳ Long-name root and a measured action cap** | Subtask of FAB-305: The CLI starts in the project folder with its Windows long name (a short root that cannot be expanded is refused first), and the 60-action cap was checked against 605 real dispatches. | ✅ Done |
| [FAB-305.3](E3-the-agent-and-its-tools/FAB-305.3-shell-served-by-the-factory-on-windows.md) | **↳ Shell served by the factory on Windows, judged by the prefix list** | Subtask of FAB-305: On native Windows, the agent's command goes through the factory's tool server, judged by the same prefix list and counted in the action cap; the CLI's `Bash` leaves the command line. | ✅ Done |
| [FAB-305.4](E3-the-agent-and-its-tools/FAB-305.4-builder-rehearses-its-criteria-commands.md) | **↳ The builder may rehearse its own plain criteria commands on Windows** | Subtask of FAB-305: The `run` tool also approves the task's criteria commands, so the foundation task can run its own tests before the project's command list exists. | ✅ Done |
| [FAB-306](E3-the-agent-and-its-tools/FAB-306-milestone-e3-a-real-agent-solves-a-real-task-with-.md) | **MILESTONE E3 — a real agent solves a real task, with cost recorded** | Probe against the real model: the agent writes the requested file, there is one usage row per turn and the total matches the database. | ✅ Done |

## E4 — Task production line

**Stage goal:** A task goes through the six states, is rejected on purpose, is reworked and completes.  
**Progress:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 8/8

| Key | Title | What it did | Status |
|---|---|---|---|
| [FAB-401](E4-task-production-line/FAB-401-the-six-states-with-each-change-stored-atomically.md) | **The six states, with each change stored atomically** | Pure state machine and transactional transition: state, report and cost in the same transaction. | ✅ Done |
| [FAB-402](E4-task-production-line/FAB-402-dependency-queue-and-specialist-team.md) | **Dependency queue and specialist team** | Promote tasks whose dependencies are done and order the queue; resolve the specialist that builds each task. | ✅ Done |
| [FAB-403](E4-task-production-line/FAB-403-acceptance-criteria-executed-automatically.md) | **Acceptance criteria executed automatically** | Read the task's `verify:` commands, run only allowed ones and tell a broken command from a wrong delivery. | ✅ Done |
| [FAB-403.1](E4-task-production-line/FAB-403.1-timeout-test-independent-of-machine-speed.md) | **↳ Timeout test independent of machine speed** | Subtask of FAB-403: The rerun-after-timeout test uses a command that never ends, instead of relying on the machine being slow. | ✅ Done |
| [FAB-403.2](E4-task-production-line/FAB-403.2-criterion-with-lost-output-is-rerun.md) | **↳ A criterion that fails with no output is rerun** | Subtask of FAB-403: A criterion that fails with a non-zero exit code and empty output is rerun up to 2 times, because the output was lost on the way. | ✅ Done |
| [FAB-403.3](E4-task-production-line/FAB-403.3-implicit-suite-does-not-run-twice.md) | **↳ The implicit suite does not run twice** | Subtask of FAB-403: When the task already declares a command that runs the suite (`mix factory.ci`), the implicit suite is not appended. | ✅ Done |
| [FAB-403.4](E4-task-production-line/FAB-403.4-uv-in-a-criterion-command.md) | **↳ `uv` may run and sync the project in a criterion command** | Subtask of FAB-403: Python projects that use `uv run pytest` as the proof command no longer have the criterion refused. | ✅ Done |
| [FAB-403.5](E4-task-production-line/FAB-403.5-verifier-runs-the-project-suite.md) | **↳ The verifier runs the project's declared suite** | Subtask of FAB-403: Besides the task's criteria, the verifier runs the project's declared test suite, and a regression elsewhere rejects the task. | ✅ Done |
| [FAB-404](E4-task-production-line/FAB-404-the-two-gates.md) | **The two gates** | Verifier (does it work?) and reviewer (is it what was asked? is it correct?). The reviewer gets no write tool. | ✅ Done |
| [FAB-404.1](E4-task-production-line/FAB-404.1-low-finding-is-a-warning.md) | **↳ A low finding is a warning, not a rejection** | Subtask of FAB-404: The reviewer rejects only on a `critical`, `high` or `medium` finding; a `low` one becomes a warning in the report and the task completes. | ✅ Done |
| [FAB-404.2](E4-task-production-line/FAB-404.2-unrunnable-criterion-blocks.md) | **↳ A criterion whose command cannot run blocks the task** | Subtask of FAB-404: The gate never approves while a command criterion could not run; the task goes to `blocked` with the reason. | ✅ Done |
| [FAB-404.3](E4-task-production-line/FAB-404.3-unrunnable-criterion-is-replanned.md) | **↳ An unrunnable criterion is replanned once instead of blocking at once** | Subtask of FAB-404: A criterion that cannot run follows the single end-of-line exit: replan once, and block only if the task already came from a replan. | ✅ Done |
| [FAB-405](E4-task-production-line/FAB-405-rejection-diagnosis-and-response-ladder.md) | **Rejection diagnosis and response ladder** | Decide HOW to redo: stronger model, another specialist, replan and, if the replacement also exhausts its cycles, hand over to a human. | ✅ Done |
| [FAB-405.1](E4-task-production-line/FAB-405.1-cycle-limit-enforced-on-every-worker-exit-path.md) | **↳ Cycle limit enforced on every worker exit path** | Subtask of FAB-405: A failed verifier or reviewer blocks the task when attempts reach the ladder maximum; an exception before the agent answers releases the task. | ✅ Done |
| [FAB-405.2](E4-task-production-line/FAB-405.2-rework-escalates-the-model-through-the-ladder.md) | **↳ Rework escalates the model through the ladder, with the diagnosis in the queue** | Subtask of FAB-405: A rework builder asks the ladder: it moves to the reinforced model, swaps the specialist for the generic builder when due, and gets the scope and turns from the diagnosis of the last rejection. | ✅ Done |
| [FAB-405.3](E4-task-production-line/FAB-405.3-replan-once-per-lineage.md) | **↳ Replan once per lineage when the cycles run out or the spend goes past the cap** | Subtask of FAB-405: A task that runs out of cycles, or spends above the redispatch cap, is split into replacements by the planner once; a replacement that fails again goes to `blocked`. | ✅ Done |
| [FAB-405.4](E4-task-production-line/FAB-405.4-replan-end-lifts-the-brake.md) | **↳ The end of a replan lifts the autopilot brake and promotes the replacements** | Subtask of FAB-405: After a replan, the replacements with no dependency become ready and the autopilot resumes on its own, with the same ceiling and rounds. | ✅ Done |
| [FAB-406](E4-task-production-line/FAB-406-spending-ceiling-per-round-and-per-task.md) | **Spending ceiling per round and per task** | The system does not let work start if it does not fit the ceiling — and never cuts work midway. | ✅ Done |
| [FAB-406.1](E4-task-production-line/FAB-406.1-default-per-task-estimate-recalibrated.md) | **↳ Default per-task estimate recalibrated** | Subtask of FAB-406: The starting per-completed-task estimate was recalibrated. | ✅ Done |
| [FAB-406.2](E4-task-production-line/FAB-406.2-budget-checked-before-each-round.md) | **↳ Budget checked before each round, estimated from the project's history** | Subtask of FAB-406: The autopilot asks the ceiling whether the next task fits BEFORE launching the round, and does not redispatch a task that has already spent too much. | ✅ Done |
| [FAB-406.3](E4-task-production-line/FAB-406.3-first-task-estimate-for-a-new-project.md) | **↳ First-task estimate for a project with no history** | Subtask of FAB-406: A new project, with no completed task, estimates its first task from the measured cost of generated projects, not from the factory's own tasks. | ✅ Done |
| [FAB-407](E4-task-production-line/FAB-407-from-request-to-tasks-the-planner.md) | **From request to tasks: the planner** | Turn a natural-language request into a validated graph of 8 to 12 tasks, stored in one transaction, and publish tasks as markdown. | ✅ Done |
| [FAB-407.1](E4-task-production-line/FAB-407.1-planner-doctrine-requires-ci-json-and-exit-code-contract.md) | **↳ Planner doctrine: ci.json in the foundation and the exit-code contract** | Subtask of FAB-407: The doctrine makes the first task create `_management/ci.json` and says a criterion command passes on exit code 0. | ✅ Done |
| [FAB-407.2](E4-task-production-line/FAB-407.2-mix-factory-plan-creates-the-project-as-its-own-git-repository.md) | **↳ `mix factory.plan` creates the project as its own git repository, with a `--domain` option** | Subtask of FAB-407: A new project is created in `generated-projects/<name>` as its own git repository; `--domain` picks the domain. | ✅ Done |
| [FAB-407.3](E4-task-production-line/FAB-407.3-1-to-12-tasks-in-a-project-with-finished-work.md) | **↳ 1 to 12 tasks in a project that already has finished work** | Subtask of FAB-407: The planner accepts 1 to 12 tasks when the project already has at least one done; the 8 to 12 range still holds for a new project. | ✅ Done |
| [FAB-407.7](E4-task-production-line/FAB-407.7-manifest-in-the-areas-brings-its-lockfile.md) | **↳ A manifest in the areas brings its lockfile** | Subtask of FAB-407: The lockfile the tests rewrite goes into the task's commit when its manifest is in the areas. | ✅ Done |
| [FAB-407.8](E4-task-production-line/FAB-407.8-planning-cost-is-recorded.md) | **↳ The planning run's cost is recorded and counts toward the autopilot ceiling** | Subtask of FAB-407: The planner call records its usage, and the autopilot starts already counting that spend. | ✅ Done |
| [FAB-407.9](E4-task-production-line/FAB-407.9-planning-again-is-refused.md) | **↳ Planning again over a planned project is refused before spending** | Subtask of FAB-407: `mix factory.plan` over a project that already has phases returns "project already exists" without calling the planner. | ✅ Done |
| [FAB-407.10](E4-task-production-line/FAB-407.10-criteria-validated-before-writing-the-plan.md) | **↳ Command criteria are validated against the allowlist before the plan is written** | Subtask of FAB-407: A plan with a command criterion the verifier could not run goes back to the planner once, with the refusals, before it is written. | ✅ Done |
| [FAB-407.4](E4-task-production-line/FAB-407.4-whole-project-conception.md) | **↳ Whole-project conception before the plan, with one human gate** | Plus of FAB-407: Plus: a request becomes a briefing, research, a conception, a critique, a validated roadmap and a one-page summary with visual directions; nothing is planned before approval. | ✅ Done |
| [FAB-407.5](E4-task-production-line/FAB-407.5-phase-milestone-plans-the-next.md) | **↳ An approved phase milestone triggers the plan of the next roadmap phase** | Plus of FAB-407: Plus: approving the conception plans phase 1; each finished phase with an approved milestone plans the next one, once; repeated failures reassess only the remaining phases. | ✅ Done |
| [FAB-408](E4-task-production-line/FAB-408-milestone-e4-rejected-on-purpose-reworked-and-done.md) | **MILESTONE E4 — rejected on purpose, reworked and done** | Permanent test: a task goes down the line from ready to done, is rejected for a wrong delivery, gets a stronger model and completes. | ✅ Done |

## E5 — Parallelism and fault tolerance

**Stage goal:** Three tasks in parallel; killing one midway does not affect the others, and it returns to the queue.  
**Progress:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩🟩 6/6

| Key | Title | What it did | Status |
|---|---|---|---|
| [FAB-501](E5-parallelism-and-fault-tolerance/FAB-501-one-supervised-process-per-task.md) | **One supervised process per task** | Supervision tree and registry of running agents; one crashing does not affect the others. | ✅ Done |
| [FAB-502](E5-parallelism-and-fault-tolerance/FAB-502-durable-queue-in-the-database.md) | **Durable queue in the database** | Enqueue work and change the task state in the same transaction (Oban). | ✅ Done |
| [FAB-502.1](E5-parallelism-and-fault-tolerance/FAB-502.1-crash-test-without-shutdown-wait.md) | **↳ Crash test without the shutdown wait** | Subtask of FAB-502: The two Oban instances of the crash test stop without the 15 s polite-shutdown grace period. | ✅ Done |
| [FAB-503](E5-parallelism-and-fault-tolerance/FAB-503-parallel-tasks-without-file-contention.md) | **Parallel tasks without file contention** | Each task's declared areas act as mutual exclusion; the number in flight respects the 8 GB profile. | ✅ Done |
| [FAB-504](E5-parallelism-and-fault-tolerance/FAB-504-recognise-the-provider-usage-limit-and-resume.md) | **Recognise the provider usage limit and resume** | On hitting the quota, pause without losing anything, sleep until the announced reset and re-arm automatically. | ✅ Done |
| [FAB-505](E5-parallelism-and-fault-tolerance/FAB-505-recover-interrupted-work.md) | **Recover interrupted work** | After a crash, find orphan tasks, restore their state and commit their partial work on behalf of the task. | ✅ Done |
| [FAB-506](E5-parallelism-and-fault-tolerance/FAB-506-milestone-e5-three-in-parallel-killing-one-does-no.md) | **MILESTONE E5 — three in parallel, killing one does not bring down the others** | Permanent test with real processes: three agents in flight, one is killed, the others continue and the killed one returns to the queue. | ✅ Done |

## E6 — Project memory

**Stage goal:** The agent cites the earlier decision, with the right source, instead of deciding again.  
**Progress:** 🟩🟩🟩🟩🟩🟩🟩🟩⬜⬜ 5/6

| Key | Title | What it did | Status |
|---|---|---|---|
| [FAB-601](E6-project-memory/FAB-601-measure-before-choosing-where-search-runs.md) | **Measure before choosing where search runs** | Measure memory and time of local embedding and choose the adapter; index dimension checked against the model. | ✅ Done |
| [FAB-602](E6-project-memory/FAB-602-store-history-as-searchable-chunks.md) | **Store history as searchable chunks** | Split the project history into chunks by section and store them with embeddings, reprocessing only what changed. | ✅ Done |
| [FAB-602.1](E6-project-memory/FAB-602.1-ingest-the-project-memory-when-a-task-completes.md) | **↳ Ingest the project memory when a task completes** | Subtask of FAB-602: The queue ingests the project's history files when a task completes, so the next dispatch retrieves them. | ✅ Done |
| [FAB-603](E6-project-memory/FAB-603-search-by-meaning-and-by-exact-term.md) | **Search by meaning and by exact term** | Hybrid search with reciprocal rank fusion, filtered by project before vector distance. | ✅ Done |
| [FAB-604](E6-project-memory/FAB-604-deliver-context-with-its-source-cited.md) | **Deliver context with its source cited** | Build the retrieved context block, citing each chunk's source, ready to go into the dispatch after the cached band. | ✅ Done |
| [FAB-604.1](E6-project-memory/FAB-604.1-memory-search-failure-dispatches-without-the-block.md) | **↳ Memory search failure dispatches without the context block** | Subtask of FAB-604: If the memory search fails, the dispatch goes ahead without the context block and with a log warning. | ✅ Done |
| [FAB-605](E6-project-memory/FAB-605-evaluate-search-quality.md) | **Evaluate search quality** | Question set with known answers; recall@8, recall@1 and MRR; search below baseline turns the block off. | ✅ Done |
| [FAB-605.1](E6-project-memory/FAB-605.1-real-corpus-ingested-once-in-the-tests.md) | **↳ Real corpus ingested once in the evaluation tests** | Subtask of FAB-605: The 3 tests against the real corpus become 1, with a single ingestion; the failing-searcher test uses a small corpus. | ✅ Done |
| [FAB-606](E6-project-memory/FAB-606-milestone-e6-the-agent-cites-the-earlier-decision.md) | **MILESTONE E6 — the agent cites the earlier decision** | Watch a real agent receive the retrieved block and cite the earlier decision with the right source. | ✅ Done |

## E7 — Dashboard and automation

**Stage goal:** A whole project followed on screen, from request to delivery, with live cost.  
**Progress:** 🟩🟩🟩🟩🟩🟩🟩🟩🟩⬜ 7/8

| Key | Title | What it did | Status |
|---|---|---|---|
| [FAB-701](E7-dashboard-and-automation/FAB-701-per-run-measurements.md) | **Per-run measurements** | The engine's event bus: start and stop of each dispatch, each turn (tokens and cost), state changes and quota. | ✅ Done |
| [FAB-701.1](E7-dashboard-and-automation/FAB-701.1-agent-loop-emits-the-turn-event.md) | **↳ The agent loop emits the turn event** | Subtask of FAB-701: Every agent turn emits `[:factory, :dispatch, :turn]`, and the console follows the dispatch live. | ✅ Done |
| [FAB-701.2](E7-dashboard-and-automation/FAB-701.2-committed-transition-emits-state-change.md) | **↳ Every committed transition emits the state-change event** | Subtask of FAB-701: Every real state change of a task emits `[:factory, :task, :transition]` after the commit, and the board updates itself. | ✅ Done |
| [FAB-702](E7-dashboard-and-automation/FAB-702-live-task-board-and-console-with-cost.md) | **Live task board and console, with cost** | LiveView with the board by state (with each task's cost) and the console with agents in flight, cost and quota. | ✅ Done |
| [FAB-702.1](E7-dashboard-and-automation/FAB-702.1-project-page-with-column-board-queue-control-and-new-project.md) | **↳ Project page: column board, queue pause/resume, new-project page and new layout** | Subtask of FAB-702: The project page operates the factory: column board, queue pause/resume, project creation and a new layout. | ✅ Done |
| [FAB-702.2](E7-dashboard-and-automation/FAB-702.2-board-visual-identity-guided-by-the-catalog.md) | **↳ Board visual identity guided by the catalog, with a contrast check** | Plus of FAB-702: Plus: the board applies the catalog's `interface` entry to itself; an automated test proves the AA contrast of the colour tokens in the light and dark themes. | ✅ Done |
| [FAB-703](E7-dashboard-and-automation/FAB-703-stop-and-resume.md) | **Stop and resume** | A button stops the task's supervised process, which returns to the queue without losing work. | ✅ Done |
| [FAB-704](E7-dashboard-and-automation/FAB-704-automatic-rounds-with-a-spending-ceiling.md) | **Automatic rounds with a spending ceiling** | Autopilot: chains rounds until a stop criterion, with mandatory spending and round ceilings. | ✅ Done |
| [FAB-704.1](E7-dashboard-and-automation/FAB-704.1-autopilot-supervised-per-project-and-rework-spend-counted.md) | **↳ Autopilot supervised per project, rework spend counted toward the cap, readable stop reason** | Subtask of FAB-704: Each autopilot lives under a supervisor, rework counts toward the spending cap and a stop shows its reason in text. | ✅ Done |
| [FAB-704.2](E7-dashboard-and-automation/FAB-704.2-first-stop-reason-is-kept.md) | **↳ The autopilot's first stop reason is kept** | Subtask of FAB-704: A late re-evaluation of an autopilot that has already stopped no longer replaces the stop reason. | ✅ Done |
| [FAB-705](E7-dashboard-and-automation/FAB-705-non-code-deliverables.md) | **Non-code deliverables** | Generic track: the artifact has its own generator and verifier, and every criterion gets a mandatory proof grade. | ✅ Done |
| [FAB-705.1](E7-dashboard-and-automation/FAB-705.1-generic-verification-closes-from-the-checkers-proof-levels.md) | **↳ Generic verification closes from the checker's proof levels** | Subtask of FAB-705: On the generic track the gate only approves if every command-less criterion is labelled by the checker. | ✅ Done |
| [FAB-705.2](E7-dashboard-and-automation/FAB-705.2-planner-doctrine-follows-the-project-track.md) | **↳ Planner doctrine follows the project track** | Subtask of FAB-705: The planner reads the software or the generic doctrine according to the project's domain. | ✅ Done |
| [FAB-706](E7-dashboard-and-automation/FAB-706-secret-scanning-before-publishing.md) | **Secret scanning before publishing** | Scan for keys and credentials in what is about to be committed or published. | ✅ Done |
| [FAB-706.1](E7-dashboard-and-automation/FAB-706.1-secret-scan-before-every-commit.md) | **↳ Secret scan before every commit** | Subtask of FAB-706: the commit refuses content holding a key and the worker blocks the task with file:line, never the value. | ✅ Done |
| [FAB-707](E7-dashboard-and-automation/FAB-707-the-real-agent-end-to-end.md) | **The real agent end to end** | Dispatch built from the task and each role's doctrine; the queue starts the real agent and closes the loop with the gates. | ✅ Done |
| [FAB-707.1](E7-dashboard-and-automation/FAB-707.1-agent-report-read-from-a-fenced-block.md) | **↳ Agent report read from a fenced block when the tool is absent** | Subtask of FAB-707: Without the `report_result` tool, the report comes in a fenced block at the end of the agent's answer. | ✅ Done |
| [FAB-707.2](E7-dashboard-and-automation/FAB-707.2-provider-hands-over-the-doctrine-isolates-connectors-and-approves-the-shell-by-prefix.md) | **↳ Provider hands over the doctrine, isolates connectors and approves the shell by prefix on Windows** | Subtask of FAB-707: The CLI adapter sends the role doctrine on stdin, isolates the session from connectors and, on Windows, approves the shell by a prefix list (with probes). | ✅ Done |
| [FAB-707.3](E7-dashboard-and-automation/FAB-707.3-each-queue-role-under-its-tracks-doctrine.md) | **↳ Each queue role under its track's doctrine** | Subtask of FAB-707: The queue picks the doctrine by track, commits the builder's areas and promotes dependents on completion. | ✅ Done |
| [FAB-707.4](E7-dashboard-and-automation/FAB-707.4-one-click-launcher.md) | **↳ One-click launcher (`START.bat` / `start.ps1`)** | Plus of FAB-707: Plus: one click on `START.bat` checks the prerequisites, starts the database and services and opens the board. | ✅ Done |
| [FAB-707.5](E7-dashboard-and-automation/FAB-707.5-launcher-builds-the-assets-when-the-css-is-missing.md) | **↳ Launcher builds the assets when deps exist but the CSS was never built** | Subtask of FAB-707: If `priv/static/assets/css/app.css` does not exist, the launcher runs `assets.setup` and `assets.build`. | ✅ Done |
| [FAB-707.6](E7-dashboard-and-automation/FAB-707.6-curated-specialist-catalog-and-team-composed-by-the-planner.md) | **↳ Curated specialist catalog and team composed by the planner** | Plus of FAB-707: Plus: the planner builds the team from a versioned specialist catalog, with origin, licence and removal criterion. | ✅ Done |
| [FAB-707.7](E7-dashboard-and-automation/FAB-707.7-performance-per-specialist-version-on-the-project-page.md) | **↳ Performance per specialist version on the project page** | Plus of FAB-707: Plus: the project page shows, per specialist version, the completed tasks, first-attempt approval and the difference to the previous version. | ✅ Done |
| [FAB-707.8](E7-dashboard-and-automation/FAB-707.8-specialist-lessons-promoted-on-repetition-or-approval.md) | **↳ Specialist lessons, promoted on repetition or approval** | Plus of FAB-707: Plus: gate findings become one-line lesson proposals; a lesson enters a new specialist version when it repeats or is approved. | ✅ Done |
| [FAB-707.9](E7-dashboard-and-automation/FAB-707.9-security-audit-at-the-phase-milestone.md) | **↳ Security audit at the phase milestone, with a pass that tries to refute each finding** | Plus of FAB-707: Plus: when the last task of a plan phase completes, one pass looks for security flaws and another tries to refute each finding; the report keeps only what survived. | ✅ Done |
| [FAB-707.11](E7-dashboard-and-automation/FAB-707.11-project-stack-decided-by-code.md) | **↳ Project stack decided by code, stored and validated when planning** | Plus of FAB-707: Plus: the project's technology stack comes from a closed table in code, not from the model's choice; a technology named in the request binds, and a deviation from the default needs a criterion and a reason. | ✅ Done |
| [FAB-707.12](E7-dashboard-and-automation/FAB-707.12-catalog-entries-injected-into-the-dispatch-by-stack-and-area.md) | **↳ Catalog entries labelled and injected into each dispatch, by stack and by area** | Plus of FAB-707: Plus: code picks up to 2 catalog entries by the project's stack and 1 more by the task's area, injects them into the dispatch and records which ones in `dispatches.injected_entries`. | ✅ Done |
| [FAB-707.13](E7-dashboard-and-automation/FAB-707.13-nine-new-catalog-entries.md) | **↳ Nine new catalog entries, all reachable from the stack** | Plus of FAB-707: Plus: the catalog goes from 5 to 14 entries (Node, pytest, python-pptx, document, FastAPI, Go, Rust, Playwright and Docker); the stack table now reaches all of them. | ✅ Done |
| [FAB-707.14](E7-dashboard-and-automation/FAB-707.14-project-profile-and-catalog-gap-as-a-task.md) | **↳ Project profile derived from its files, and a catalog gap that becomes a blocked task** | Plus of FAB-707: Plus: `Factory.Profile` reads stack, proof command and conventions from disk and sends the result in every dispatch; a profile label with no catalog entry becomes a blocked task. | ✅ Done |
| [FAB-707.15](E7-dashboard-and-automation/FAB-707.15-lean-a-b-canary-to-measure-a-catalog-entry.md) | **↳ Lean A/B canary that measures one catalog entry against hidden criteria** | Plus of FAB-707: Plus: `mix factory.canary` builds the same mini-project WITH and WITHOUT an entry, n times each, checks criteria the agent never saw and answers keep or retire. | ✅ Done |
| [FAB-707.19](E7-dashboard-and-automation/FAB-707.19-base-language-label-covered-by-its-stack.md) | **↳ Base language label covered by its stack's entries** | Plus of FAB-707: Plus: a Python project with FastAPI or pytest no longer produces the false "python" catalog gap. | ✅ Done |
| [FAB-707.20](E7-dashboard-and-automation/FAB-707.20-run-refuses-git-writes.md) | **↳ The run tool refuses git writes; commits go through the area-restricted path** | Subtask of FAB-707: The agent can no longer commit through the `run` tool: only git reads pass, and the commit stays with the system, restricted to the task's areas. | ✅ Done |
| [FAB-707.21](E7-dashboard-and-automation/FAB-707.21-initial-gitignore-covers-caches.md) | **↳ The initial .gitignore covers generated caches** | Subtask of FAB-707: A new project's `.gitignore` lists the caches and artifacts of the catalog's stacks, so the files the tests generate no longer block the commit. | ✅ Done |
| [FAB-707.22](E7-dashboard-and-automation/FAB-707.22-refused-commit-sends-the-task-back.md) | **↳ A refused commit sends the task back instead of completing it** | Subtask of FAB-707: A task only completes with its work committed: a refused commit goes back to the builder with the reason. | ✅ Done |
| [FAB-707.18](E7-dashboard-and-automation/FAB-707.18-on-demand-catalog.md) | **↳ On-demand catalog: index in the dispatch, entry bodies on request** | Plus of FAB-707: Plus: the dispatch announces a catalog index and the agent can request any entry's body with the read-only `catalog(id)` tool. | ✅ Done |
| [FAB-707.23](E7-dashboard-and-automation/FAB-707.23-agent-uses-the-catalog-index.md) | **↳ The agent uses the catalog index (three levers)** | Plus of FAB-707: Plus: the index becomes a trigger, the doctrine tells the agent to consult it and the file tools remind the right entry the moment the file is touched; the agent now requests the entry's body. | ✅ Done |
| [FAB-707.17](E7-dashboard-and-automation/FAB-707.17-external-knowledge-funnel.md) | **↳ External knowledge funnel: research, distil and measure every catalog entry** | Plus of FAB-707: Plus: the catalog grows through a funnel (research, distillation with origin and licence, a canary comparing with and without the entry); no entry stays without a measured gain. | ✅ Done |
| [FAB-707.24](E7-dashboard-and-automation/FAB-707.24-quota-wall-waits-and-resumes.md) | **↳ Quota wall: the canary waits and repeats, the autopilot wakes at the right time** | Plus of FAB-707: Plus: a run that hits the quota does not count, the canary sleeps until the reopening and repeats it; the reopening time printed by the CLI is now read correctly. | ✅ Done |
| [FAB-707.25](E7-dashboard-and-automation/FAB-707.25-defects-found-by-the-real-ab.md) | **↳ Production defects found by the real catalog comparison** | Plus of FAB-707: Plus: eight defects that only showed up when running whole projects with and without the catalog, each fixed with a test. | ✅ Done |
| [FAB-708](E7-dashboard-and-automation/FAB-708-milestone-e7-a-whole-project-no-intervention-follo.md) | **MILESTONE E7 — a whole project, no intervention, followed on screen** | From request to delivery with a single human intervention (the request), with a spending ceiling and live cost. | ✅ Done |
