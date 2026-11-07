---
id: product-capability
version: 1
origin: "distilled from affaan-m/everything-claude-code skills/product-capability/SKILL.md @d2ef2680 (fetched 2026-11-07 via raw.githubusercontent.com; the tool returned a paraphrase, not the byte-exact file, so the wording is original and only the structure of the source is kept). The source's duplicated front-matter fence is not reproduced."
license: "MIT (everything-claude-code)"
reviewed: 2026-11-07
remove-when: "plans written with and without this entry show the same invariants, lifecycle tasks and registered open questions, or the factory stops planning from free-text requests"
proof: "every invariant of the plan is the subject of a task criterion whose command is a test that tries to break it and expects refusal"
labels: role-planner
---

## Scope

A capability contract written BEFORE the task list. It turns a loose request into rules the
tasks can check. Ask what must always be true, not only what the user can do.

## Invariants

- An invariant is a sentence with "never" or "at most": never two bookings on the same
  resource and slot, never a negative stock, never a cancelled item reactivated.
- Each invariant gets its own task criterion that ATTEMPTS the violation and expects refusal:
  `mix test test/booking_test.exs` where the test books the same slot twice and asserts the
  second call is rejected. A criterion that only checks the happy path does not prove it.
- Enforce at the lowest layer that can: a unique constraint or exclusion constraint in the
  database beats a check in the controller, because concurrent requests pass a controller
  check together. Say which layer in the task, and put it in `areas`.

## Trust boundaries

- List who may do each action (the person who owns the item, staff, an administrator, an
  anonymous visitor) and where identity is established. Each boundary becomes a criterion
  that calls the action as the wrong actor and expects a refusal.
- Input from outside (forms, webhooks, imports) is validated at the edge; the contract says
  which fields and limits (length, range, past dates).

## Lifecycle

- For every object, write the states and the allowed transitions: created, confirmed,
  cancelled, expired, completed. Name what triggers each (a user action, a timer) and what
  each releases (a cancelled booking frees its slot).
- Timers and expiry are tasks of their own, with a time they can test without waiting
  (inject the clock).
- A transition table gives one criterion per forbidden transition (cancel twice, confirm
  after expiry).

## Rollout and data

- Say what already exists: a migration over live rows needs a backfill step and a way back.
  A first release with no data says so, instead of leaving the question.
- Name what is NOT in this release (non-goals). Missing non-goals are where scope creeps.

## Open questions

- Anything the request leaves undecided (cancellation window, payment, time zones, who may
  edit) is recorded as a question with the default the plan assumes and the task that would
  change if the answer differs. Never invent the answer silently, and do not block the plan
  waiting for it.
- Label each rule as fixed policy, a preference, or open.

## Proof

- Reading the plan, every invariant, boundary and transition maps to a criterion with a
  runnable command, and the open questions appear as questions, not as facts.
