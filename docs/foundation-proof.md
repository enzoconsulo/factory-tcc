# Foundation proof

The foundation proof is a battery of scenarios that runs the factory's own road — the queue
worker in `:worktree`, the workspace, the dependency setup and its store, the managed install,
the agent's tools, the planner, the autopilot and the board — with a scripted fake provider, real
git and the test database. No model is called and no network is used. It exists so that the
environment defects a first real run of a new stack would find (an installer cut half way, a
store emptied through a junction, a lockfile left out of the commit, a formatter failing on what
the factory itself wrote, a block by the environment sent to the planner) are found by a test
first.

## What it guarantees

For every ecosystem of `Factory.Ecosystems.catalog/0` that manages its dependencies:

| Scenario | What has to hold |
|---|---|
| P1 | A builder that writes the manifest and asks for the installer gets it run by the managed install, the lockfile enters the task's commit and the task goes on to the verifier. Where the factory can read the manifest (`lock_check`, Node today), a session that ends with a manifest declaring dependencies and no lockfile has its commit refused with the command to run, and no verifier is dispatched. |
| P2 | An installer asked by an agent has the installer's limit, not the limit of an ordinary command; past it the machine kills it with its children and says so; the next request starts on a clean dependency directory. The client's limit and the session's wall are above the installer's. |
| P3 | Installers run in a tree that shares its dependencies (one package less, one package more, frozen) leave the shared side — the store, or the main tree's copy — as it was. |
| P4 | A store changed from outside is installed again in place; the trees linked to it see it whole again. |
| P9 | A new task's tree gets the dependencies and the project's suite, which uses a binary of them, passes in it. |

And once for the whole factory:

| Scenario | What has to hold |
|---|---|
| P5 | A `_management/ci.json` with a wrong shape (`stages` as an object, a missing key, broken JSON) is refused by the builder's `write` tool with the schema's message; put there past the tools, the commit is refused in one line; already on the main branch, a whole cycle builder then verifier ends with no exception and no discarded job. |
| P6 | A substitute replanned again gets unique codes, the planner's cost is recorded, and it inherits the `_management/ci.json` its original wrote. |
| P7 | A builder that declares `kind: environment` sends the task once to the planner (motive `environment: <text>`, no model step); a substitute that declares it again blocks for a human with the planner unasked; "Reopen" on the board creates a clone that finishes once the environment is fixed. |
| P8 | A project created by the factory under `core.autocrlf=true`, with the JSON the factory writes in `_management/`, passes a format check in a task's tree. |
| P10 | The autopilot with `foundation_only` concludes the foundation layer, stops with `:foundation_done` and leaves the next layer untouched. |

The battery is part of the plain `mix test` (tag `:foundation`, not excluded), so no integration
closes with it red.

## Running it

    mix factory.foundation                    # the battery, and the table ecosystem x scenario
    mix factory.foundation --ecosystem node   # one ecosystem (plus the scenarios of all)
    mix factory.foundation --real             # also the paid probe of the real claude CLI

Each cell of the table says its degree: `real` (the toolchain is on this machine and the scenario
used it), `double` (the installer is a double), `n/a` (with the reason under the table) or
`FAIL`. The task exits with a non-zero status when any cell fails. It is also the `foundation`
stage of `_management/ci.json` (`fast: false`, so it runs in the full CI only).

## Adding an ecosystem, a stack or a catalog entry

1. Declare the ecosystem in `lib/factory/ecosystems.ex` with `deps: :managed` (with its
   `installers`, `setup` and `mutators`) or `deps: :toolchain`.
2. Add its sheet to `lib/factory/foundation.ex`: the manifest and lockfile of an example project,
   the smaller manifest, the installer and the frozen installer the scripted builder asks for,
   the dependency directory, how a dependency is made locally without network, the files the
   installer double writes, the program whose presence enables the `real` degree, and, for each
   scenario that does not apply, the reason.
3. A stack label or a catalog label that builds on an ecosystem is placed in `@label_ecosystems`
   (or in `@no_ecosystem` when it builds on none).
4. Run `mix factory.foundation --ecosystem <id>`.

`test/factory/foundation/entry_rule_test.exs` enforces the rule: an ecosystem, a stack label or a
catalog entry pointing to an ecosystem with no sheet fails the suite with the sentence
"add a foundation sheet for <id> (lib/factory/foundation.ex) and run mix factory.foundation".

A scenario that turns red because of a defect of `lib/` is not worked around in the scenario: the
cell is skipped with the invariant that failed and the file to fix, and the table shows it as
`FAIL` until the fix lands.

## When to run `--real`

The fake provider goes through the factory's own agent loop, not through the `claude` CLI and its
tool server, so it cannot see the CLI's own per-call timeout. `--real` opens one real, cheap
session with a 75 s tool call and prints the CLI version. Run it when the `claude` CLI is
updated (its limit may change name or value) and before opening a real run.

## The short real foundation

Once per new stack, and on the first real run after a change to this proof, before any long run:
enable the autopilot with `foundation_only` (a low spend cap and a few rounds, with
`FACTORY_NO_RELOAD=1`). The verdict is binary and read in the database: the foundation layer
concluded, with no blocked task, no environment cycle and no substitute. If it passed, the long
run may start on the same project. If it did not, what failed becomes a fix before spending more,
and the long run does not start.
