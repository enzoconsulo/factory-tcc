---
id: api-design
version: 1
origin: "distilled from affaan-m/everything-claude-code .agents/skills/api-design/SKILL.md @d2ef2680594f9a17526a6e1a2e18b3d242c5d17b (MIT, Copyright 2026 Affaan Mustafa); protocol facts checked against RFC 9110, RFC 9457, RFC 6585 and RFC 8594. Source errors corrected, not copied: validation answered with both 400 and 422, a cursor keyed on a bare id (UUIDs do not sort by time) while the list orders by created_at, 403 for another owner's resource (leaks existence), `req.json()` without a try/catch, and `X-RateLimit-*` presented as a standard."
license: "MIT (everything-claude-code); RFC facts cited by number, no text copied"
reviewed: 2026-11-08
remove-when: "reviewers find no difference in status codes, error bodies, cursors and 404-for-foreign-resource against the generic role, or the factory stops generating HTTP APIs"
proof: "a request per rule: malformed body, foreign id, past-the-end cursor, burst past the limit; each answers the status and header named here"
labels: api-design
---

## Status codes: one decision per kind of failure

- `POST` that creates answers `201` with a `Location` header; `DELETE` and an update with
  nothing to return answer `204` with no body.
- A body that does not parse is `400`. A body that parses but breaks the rules is `422`.
  Pick that split once and apply it to every endpoint; the same mistake must never be `400`
  on one route and `422` on another. `JSON.parse` / `req.json()` throws on bad input:
  catch it and answer `400`, never let it become `500`.
- Duplicate or stale-state writes are `409`. No credentials is `401`; known caller, not
  allowed is `403`.
- A resource that belongs to someone else is `404`, the same answer as one that does not
  exist: `403` there tells an attacker which ids exist.
- The owner comes from the authenticated session, never from a body field, query string or
  path segment the caller can edit.

## Error body

- One shape for every error: RFC 9457 problem details, `Content-Type: application/problem+json`,
  members `type`, `title`, `status`, `detail`, plus an `errors` array (`field`, `message`) for
  validation. Never send `err.Error()`, a stack trace or SQL text to the client.

## Collections

- Page by keyset when the list can be large: the cursor encodes the last row's sort values
  AND a unique tiebreaker (`created_at`, then `id`), and the query orders by exactly those.
  Comparing a random UUID with `>` is not an order. The client treats the cursor as opaque
  (base64 is not secrecy); fetch `limit + 1` rows to know whether a next page exists.
- Clamp `limit` to a maximum and give it a default. Offset paging drifts when rows are
  inserted between pages, and a `total` count is a full scan on a big table.

## Retries and limits

- `PUT` and `DELETE` are idempotent; `POST` is not. For a create that clients retry from flaky
  connections, accept an `Idempotency-Key` header (an IETF draft, widely implemented) and
  return the first result for a repeated key.
- Past the limit answer `429` with `Retry-After` in seconds (RFC 6585). `X-RateLimit-*` is a
  convention, not a standard; whichever names you use, use them on every response. An
  in-memory counter is per instance: behind several instances it needs a shared store.

## Evolution

- Adding a field or endpoint is not breaking; removing, renaming or retyping one is. Retire
  with `Sunset` (RFC 8594) and a documented date, not a guess.
- Plural nouns in paths, no verbs except for actions that are not CRUD
  (`POST /orders/{id}/cancel`).
- Validate every input at the edge with a schema library; reject unknown fields or ignore
  them on purpose.
