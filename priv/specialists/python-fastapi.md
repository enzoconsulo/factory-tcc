---
id: python-fastapi
version: 1
origin: "official FastAPI, Pydantic v2, SQLAlchemy 2.0, HTTPX and PostgreSQL documentation (consulted 2026-11-03), plus cross-cutting themes from affaan-m/everything-claude-code skills/fastapi-patterns/SKILL.md @b38be6a7 (MIT) — two ECC points (authentication with python-jose/passlib; PATCH with null) were not followed"
license: "public FastAPI/Pydantic/SQLAlchemy/HTTPX/PostgreSQL documentation; cross-cutting themes MIT (everything-claude-code)"
reviewed: 2026-11-03
remove-when: "no active project uses FastAPI, or the per-version metric shows no gain over 10 tasks"
proof: "uv run pytest"
labels: fastapi
---

## Tests with `AsyncClient`

- `app.dependency_overrides[get_db] = other` only replaces the dependency if `get_db` is
  the SAME function object used in `Depends(get_db)` in the router — fastapi.tiangolo.com/
  advanced/testing-dependencies/ (2026-11-03). A router importing `get_db` from another
  module, or a test referencing a redefined copy: the override does not match, the real
  dependency stays active and the test hits the production database without warning.
- httpx's `ASGITransport` does NOT trigger the application's lifespan (`startup`/
  `shutdown`) — python-httpx.org/advanced/transports/ (2026-11-03). The table the test
  expects is not born from a `startup` that never runs; create it in the fixture
  (`Base.metadata.create_all` or a migration), or every test that depends on it fails with
  "table does not exist".

## Concurrency and connection

- A synchronous SQLAlchemy `Session` inside an `async def` route blocks the entire event
  loop, not just the current request — fastapi.tiangolo.com/async/ (2026-11-03): only a
  plain `def` route runs in an external threadpool; in `async def`, a blocking call stalls
  the server for ALL concurrent requests. Synchronous SQLAlchemy needs `def`; to keep
  `async def`, use an async engine (`sqlalchemy[asyncio]` + `AsyncSession`).
- `sqlite+aiosqlite:///:memory:` creates one database per CONNECTION —
  docs.sqlalchemy.org/en/20/dialects/sqlite.html (2026-11-03): without a shared cache,
  connections do not see the same `:memory:`. The default pool opens a new connection per
  test `Session`, each with an empty database different from the one the fixture populated.
  Force `poolclass=StaticPool` to reuse one connection — all sessions share a single
  transaction.

## Pagination and partial update

- `LIMIT`/`OFFSET` without a unique-order `ORDER BY` does not guarantee the same order
  between calls — postgresql.org/docs/current/queries-limit.html (2026-11-03): the
  optimizer may change plan and order depending on the `LIMIT`. Paginate with `order_by` on
  a non-repeating column; never trust insertion order.
- `model_dump(exclude_unset=True)` only excludes the field the client did NOT send —
  pydantic.dev/docs/validation/latest/concepts/serialization/ (2026-11-03). A field sent as
  an explicit `null` is "set" and appears in the dump as `None`: a PATCH that applies this
  directly writes `None`, not "nothing changed". Treat an explicit `null` as clearing the
  field (or reject it, if required) — `exclude_unset` alone does not guard against this.

## Write race

- Two sign-ups racing on the same unique value are only stopped by the database
  constraint, never by a pre-check SELECT — docs.sqlalchemy.org/en/20/orm/
  session_transaction.html (2026-11-03) documents catching the commit's `IntegrityError` as
  the pattern for detecting a duplicate. A `SELECT` before the `INSERT` leaves a window where
  the other request gets through; only the unique index, with `IntegrityError` at commit, is
  a real guarantee — catch it and translate it to the right HTTP status.

## Do not recommend

- `python-jose` + `passlib`: active maintenance not confirmed on the official pages. Prefer
  `PyJWT` for the token and `bcrypt` directly (or a hasher with confirmed maintenance).
