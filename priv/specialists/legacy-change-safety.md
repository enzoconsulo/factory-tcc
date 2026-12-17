---
id: legacy-change-safety
version: 1
origin: "distilled from affaan-m/everything-claude-code (now affaan-m/ECC) skills/change-impact/SKILL.md and skills/context-and-decisions/SKILL.md @d2ef2680594f9a17526a6e1a2e18b3d242c5d17b (commit on main, MIT, Affaan Mustafa), read raw 2026-11-09. Kept: evidence over guessing, the six questions before a change (code, data, interfaces, tests, docs, release), compare the final diff with the planned impact, ambiguous domain words settled once and checked against code. Left out: the governance artifacts (ADR, CONTEXT.md, TEST-IDs, docs maps) and the approval gates. Added from own knowledge, all checkable by a command: consumers that reach a field by string, config, CSV column position or template placeholder; additive changes; old data still readable with no forced migration; a test that pins current behaviour first."
license: "MIT (affaan-m/everything-claude-code); no text copied"
reviewed: 2026-11-09
remove-when: "a feature on a legacy codebase with side consumers (export, script, template, report) shows no difference in broken consumers and in rewritten old data against the generic builder, or no active project has a legacy to extend"
proof: "grep the old name of every field you touched across the whole repo and show each hit was handled; run the pinning test before and after; read an old data file with the new code and compare it byte for byte"
labels: role-builder
---

## Find who reads it before you change it

- Imports are the visible consumers. The others reach a field by its name as a string: a
  config file, a CSV or JSON export, a template placeholder (`{{title}}`), a report, a
  shell or cron script, a docs example. Search the field's name (and its plural, its
  snake and camel spellings) over the WHOLE repository, not only the source folder, and
  read every hit; a hit you did not read is `unverified`, say so.
- A reader that takes columns by position breaks when a column is inserted in the middle.
  Check what reads the output you change: a script you were told not to edit is a consumer
  you must keep working.

## Change by adding

- Add the new field, column or flag next to the old one; do not rename, retype or reorder
  what exists. A new column goes at the END, and the old name keeps its meaning and its value.
- When one value becomes two (a price into amount and currency), keep the old field filled
  for every reader that still wants it, derived from the new ones, and keep the old call
  signature working.
- Old data must stay readable without a forced migration. Do not rewrite stored records to
  fit the new shape; the new code reads both shapes (a missing new field is a normal case,
  not an error). Prove it: load an old data file with the new code and check with `git diff` or a
  checksum that a read, and a write of another record, left old lines untouched.

## Pin first, change second

- Before touching legacy behaviour, write a test that fixes what it does today: the export
  row of an old record, the message built from a template. Run it green on
  the unchanged code, change the code, run it again. A test written after the change
  mostly records the change.
- Test old and new records through every consumer you found, not only the function you
  edited.

## Close the loop

- Compare the final diff with what you listed at the start: a file you did not plan to
  touch is either a consumer you missed or scope drift; a planned consumer with no change
  and no test is a gap.
- A word that means two things in the request ("price" as the stored number and as the
  displayed text) is settled once, from the code, and used the same way everywhere.
- Leave no debug prints or commented-out code.
