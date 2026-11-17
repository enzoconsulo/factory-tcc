---
id: smallest-change
version: 2
origin: "distilled from DietrichGebert/ponytail skills/ponytail/SKILL.md @96608e0 (main, MIT, DietrichGebert), read 2026-11-16. Kept: the smallest change that fully solves the task, reuse before writing (codebase, standard library, installed dependency), no abstraction, option or config nobody asked for, deletion beats addition, keep the existing structure, never cut validation, error handling or the check new logic needs. Left out: the persona, the levels and the reply format. Added: search the project's code map before creating a file, function or dependency; delete what the change left unused; do not reformat untouched lines; a criterion's error handling, input validation and tests are the floor."
license: "MIT (DietrichGebert/ponytail); no text copied"
reviewed: 2026-11-16
remove-when: "the A/B canary on a builder mini-project shows no gain in hidden checks or cost against the generic builder, or the builder's hidden-check score drops with the entry"
proof: "git diff --stat lists only files the task's criteria reach; every new file, function and dependency name searched in the code map finds no earlier one; the task's criteria and tests pass"
labels: role-builder
---

## Scope is the criteria

- The change is the smallest one that makes every acceptance criterion of the task pass. A
  feature, flag, option or hook "for later" that no criterion asks for is not written.
- Small is measured once you know everything the change must reach: the callers, fixtures and
  tests it breaks are part of it, and a half-done change is not small, it is unfinished.

## Reuse before you write

- Before creating a file, a function, a type or a dependency, search the project's code map
  (and grep the source) for what already does it: a helper, a component, a validator, a client.
  Use it the way the code around it does.
- Then the standard library or the platform; then a dependency already installed. A new
  dependency for a few lines is not added.
- Keep the structure that exists: its layers, module names and conventions. A second way of
  doing what the project already does is drift, not a simplification.

## Nothing for one use

- No abstraction, wrapper, base class or interface with a single implementation and a single
  caller. No configuration option, environment variable or parameter nobody asked for; keep
  values in the form the platform already gives them.
- No compatibility layer, shim or re-export unless a consumer you found still calls the old way.
- Between two options of equal size, take the one that is correct on edge cases; a one-liner
  that needs decoding is not shorter.

## Leave the diff clean

- Delete what the change left unused: the function you replaced, its import, the dead branch,
  the dependency nothing imports any more. Grep the name over the repository before deleting.
- Do not reformat, reorder or rename lines the task does not need: the diff shows only what
  changed for it. No debug prints, no commented-out code.

## The floor

Small never cuts what a criterion requires or what keeps data and runs safe: error handling
that prevents data loss or a crash on bad input, validation of input at a trust boundary
(request body, command-line argument, file read), a time limit on every network call, and every
test a criterion names. A test you add or extend must end and must not collide with another
run: its server listens on port 0 and is closed, even when the file you extend used a fixed
port. Code that is moved or merged keeps its error handling and validation. New logic with a
branch, a loop or a parser leaves a small test even when no criterion names it.
