---
id: postgres-performance
version: 1
origin: "distilled from supabase/agent-skills skills/supabase-postgres-best-practices references (query-*, schema-*, data-*, lock-*, monitor-explain-analyze) @c9be0e931b7930f7d02126d04774d904c381e7d7 (MIT), kept only where it is plain PostgreSQL. Cut: everything RLS, auth.uid(), Supabase pooler and extension advice. Not followed: the pool-size arithmetic formula (unreferenced). Added from the official PostgreSQL docs (postgresql.org/docs/current/sql-createindex.html and sql-altertable.html, consulted 2026-11-08): CREATE INDEX CONCURRENTLY, ADD CONSTRAINT ... NOT VALID plus VALIDATE CONSTRAINT, and when SET NOT NULL skips the scan."
license: "MIT (supabase/agent-skills); PostgreSQL documentation facts, no text copied"
reviewed: 2026-11-08
remove-when: "EXPLAIN plans and lock waits on a migration show no difference against the generic role, or the factory stops generating Postgres-backed projects"
proof: "EXPLAIN (ANALYZE, BUFFERS) of each hot query shows an Index Scan and no Seq Scan with a large 'Rows Removed by Filter'; every migration on a table with rows is safe to run while the app serves writes"
labels: postgres-performance
---

## Indexes

- Postgres does NOT index a foreign key column. Index every referencing column, or the join
  and the `ON DELETE CASCADE` of the parent scan the whole child table.
- Composite index: equality columns first, range column last (`(status, created_at)`).
  A query that filters only on the second column cannot use it (leftmost prefix).
- A partial index (`... where deleted_at is null`) is smaller and only serves queries that
  repeat the same predicate; write the predicate in the query too.
- `INCLUDE (name, total)` adds columns that are selected but not filtered, so an index-only scan
  skips the table.

## Paging, N+1 and batches

- `OFFSET n` reads and discards n rows: page 10000 is slow. Page by keyset with a row
  comparison over ALL sort columns: `where (created_at, id) < ($1, $2) order by created_at desc,
  id desc limit 20`, backed by an index on exactly those columns.
- A loop of one query per item becomes `where user_id = any($1)` or a join. A loop of inserts
  becomes one multi-row `insert ... values (...), (...)`.

## Types, keys and transactions

- `bigint generated always as identity`, not `int`/`serial`; `timestamptz`, not `timestamp`;
  `text`, not `varchar(n)`; `numeric` for money, never float. Random UUIDv4 keys scatter inserts
  across the index: prefer a time-ordered key.
- Keep a transaction short: no HTTP call or user wait between `begin` and `commit`, and do the
  validation before opening it. A worker queue claims rows with `for update skip locked`.
- `EXPLAIN (ANALYZE, BUFFERS)` EXECUTES the statement: wrap an `update`/`delete` in a
  transaction and `rollback`.

## Migrations that do not stop writes

PostgreSQL docs: a plain `CREATE INDEX` locks out writes until it ends.

- `CREATE INDEX CONCURRENTLY` does not, but it cannot run inside a transaction block (turn off the
  migration's transaction) and a failure leaves an INVALID index: drop it and retry.
- A new constraint on a big table: `ADD CONSTRAINT ... NOT VALID` (new writes are checked at
  once, no scan), then `VALIDATE CONSTRAINT` in a later step (it only takes `SHARE UPDATE
  EXCLUSIVE`).
- `SET NOT NULL` scans the table under `ACCESS EXCLUSIVE`, unless a valid `CHECK (col is not
  null)` already proves it: add that check NOT VALID, validate it, then set NOT NULL.
- Expand, then contract: add the new nullable column, backfill in batches (a loop of bounded
  `update ... where id between a and b`, one transaction each), switch the code, and only in a
  later release drop the old column. Set `lock_timeout` on the DDL so it fails instead of queueing
  behind a long transaction and blocking everyone behind it.
