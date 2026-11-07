---
id: user-personas
version: 1
origin: "distilled from phuryn/pm-skills @2a12295a7717569baa7be181b4cfebe3ca38a6bb, pm-market-research/skills/user-personas (fetched 2026-11-07 via raw.githubusercontent.com; the tool returned a summary, not the byte-exact file, so the text is original). The step that turns personas into flows and screens before any UI task is added by the factory."
license: "MIT (pm-skills)"
reviewed: 2026-11-07
remove-when: "plans written with and without this entry show the same persona-before-UI ordering and the same per-role flows"
proof: "a persona task exists, every screen task depends on it, and each persona has at least one flow with a criterion that a command checks"
labels: role-planner
---

## Scope

Personas as inputs to the plan: they decide which flows and screens exist, in which order, and
what each screen must make easy. They come BEFORE the first UI task and the UI tasks depend
on them.

## Behavioural, not demographic

- Define a persona by what it does and in which situation, not by age or job title. For a
  booking product the roles are usually: the one who books, the one who is booked (staff,
  a resource owner), and the one who administers. Name them by the role, one line each.
- Three personas at most. A fourth is a variant of one of them.

## Per persona (keep each short)

- Primary job to be done: the outcome, the context, the frequency (daily, once a month).
- Top three pains, ordered by severity (double bookings, no confirmation, cannot find the
  free slot, cancelling needs a phone call).
- Top three gains, each with a measure (books in under four taps, sees the day on one
  screen).
- One counterintuitive insight: a behaviour that would change a design decision. Example:
  administrators check the agenda on a phone between tasks, so the day view must work on a
  narrow screen, which is not what the desktop-first plan assumed.
- Data gaps: what is guessed and not known. List them as open questions; do not fill them
  with invented quotes or numbers.

## From persona to plan

- Each job becomes a flow: the steps from trigger to outcome, including the failure step
  (the slot is gone, the session expired). Each flow becomes a story and then a screen task.
- The persona task comes first and produces a short file (`docs/personas.md`, `docs/flows.md`)
  that lists personas and flows. Screen tasks list it in their context and depend on it.
- A screen exists because a flow needs it. A screen no persona uses is dropped from the plan.
- Role differences become permission criteria: the booker cannot open the agenda of others;
  the administrator can cancel any booking. Each one is a test.
- Cover the three states of every screen (loading, empty, error) in the flow, since a persona
  meets them.

## Proof

- Read the task graph: the persona task has no UI ancestor, every UI task has it as an
  ancestor, and each persona appears in at least one criterion with a command.
