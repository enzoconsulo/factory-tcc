---
id: sql-ecto
version: 2
origin: "patterns already used in this factory (partial unique index on specialists, the planner's Multi, backup round trip)"
license: "own"
reviewed: 2026-10-26
remove-when: "no active project uses Ecto, or the per-version metric shows no gain over 10 tasks"
proof: "mix ecto.migrate && mix test"
labels: ecto, postgres
---

## Migrations

- A migration is immutable once committed: fixing means a new migration. Prefer a reversible
  `change/0`; an irreversible operation (data, SQL `execute`) declares `up/0` and `down/0`.
- A new column on a table that has rows is either nullable or has a `default`. `null: false`
  without a default breaks the database of anyone who already has data.
- A business rule the database can guarantee goes to the database: `unique_index`,
  `check_constraint`, `references(..., on_delete: ...)`. A PARTIAL unique index
  (`where: "active"`) is the form of "only one active per key".

## Changesets

- Every database constraint has its pair in the changeset (`unique_constraint`,
  `check_constraint`, `assoc_constraint`) with the SAME `name:` as the index. Without the
  pair, the violation becomes an exception instead of a changeset error.
- `cast/3` receives an explicit list of allowed fields; system fields (status, counters,
  keys owned by someone else) never enter the user-input cast.
- Editing a schema or changeset means reading the whole of it, not only the line you add. A
  field list inherited from older code is not evidence that it is right: check each entry
  against "does the person at the form decide this value?" and take out what the code owns.

## Queries and transactions

- A write across several tables that must be all-or-nothing goes in a single `Ecto.Multi`;
  validate BEFORE opening the transaction whatever can be validated without the database.
- An external value in a query always uses `^` (pin); `fragment/1` only with `?`
  placeholders, never with string interpolation.
- A list that shows an association uses `preload` (or `join` + `preload`) once, not one query
  per item (N+1).
- Aggregation (count, average, percentage) is done in SQL (`group_by`, `count`, `avg`,
  `filter`), not by loading rows to sum in Elixir.
- Dates in `:utc_datetime_usec`, like the rest of the schema; time comparison in the database.

## Tests

- A query test seeds the minimum rows that tell the case apart (e.g. two versions, one
  approved on the first try and one not) and checks the exact number, not "greater than zero".
- A test that runs `pg_restore`/DDL is isolated from the concurrent suite.
