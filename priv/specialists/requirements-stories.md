---
id: requirements-stories
version: 1
origin: "distilled from phuryn/pm-skills @2a12295a7717569baa7be181b4cfebe3ca38a6bb, pm-execution/skills/job-stories, user-stories and create-prd (fetched 2026-11-07 via raw.githubusercontent.com; the fetch tool returned summaries, not the byte-exact files, so the text is original). The criteria-to-command mapping is added by the factory, it is not in the sources."
license: "MIT (pm-skills)"
reviewed: 2026-11-07
remove-when: "plans written with and without this entry show the same share of criteria with a concrete value and a command, and the same edge and error criteria"
proof: "each story's criteria are rows of a table: situation, value, command; the command runs and fails when the behaviour is removed"
labels: role-planner
retired: yes
---

## Scope

How to write stories whose acceptance criteria are the task's `verificar:`. A criterion that
no command can decide is a wish, not a criterion.

## Job story

- Form: "When <situation>, I want <motivation>, so I can <outcome>". The situation is a fact
  (the slot I wanted was just taken), not a role. Use "As a <role>" only when the role changes
  permissions.
- One story per outcome. A story that needs "and" in its outcome splits in two.

## Criteria that a command can decide

- Write each criterion as: given a state, an action, an exact result. "Booking the same court
  at 10:00 twice returns 409 with the message `slot taken`" is testable; "avoids conflicts"
  is not.
- Put the number or the quoted value in the text (status code, count, message, limit).
- Map each criterion to one command that exits non-zero on failure:
  `mix test test/booking_test.exs --only double_booking`, or `curl -s -o /dev/null -w '%{http_code}'
  localhost:4000/...` compared with the expected code. Prefer a named test per criterion.
- The test must fail without the feature. Write it so it can: the second booking is what
  proves the rule, the first one proves nothing.

## Edge and error criteria are their own criteria

- For each story add separate rows, not a sentence inside the happy path: empty input, a
  date in the past, the maximum length, the item already cancelled, a missing or unknown id,
  a second identical request, a wrong user.
- Each error has the observable response (code and message) and the state afterwards: the
  data is unchanged.
- 4 to 8 criteria per story: recognising the situation, the main action, feedback to the
  user, the outcome, the edge, the error.

## Size and order

- A story fits one task (about 2 areas). If its criteria need three layers, cut it
  vertically: the thinnest path through storage, logic and screen first.
- Order by dependency: stories that create data before those that read or cancel it.
- A story that depends on a decision still open is written with the assumed answer and
  flagged as an open question, not skipped.

## PRD fields that matter to a plan

- Problem statement, non-goals, success measure (a number), constraints, open questions. Of
  these, non-goals and open questions are the ones plans usually lack.

## Proof

- Take any criterion of the plan: it names a value, its command is allowlisted, and removing
  the feature turns that command red.
