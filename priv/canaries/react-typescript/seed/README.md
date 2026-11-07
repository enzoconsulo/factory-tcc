# Team activity feed

A Vite + React + TypeScript (strict) starter. `src/ActivityFeed.tsx` is where the feed goes;
`src/types.ts` has the event type.

## The activity service

- `GET /api/activity` answers `{ "events": [ ... ] }`. Each event has `id`, `actor`, `kind`
  (`comment`, `deploy` or `alert`), `title`, `details`, `at` (ISO 8601) and optionally `url`.
  The `url` is typed in by the integrations, so it can be any string.
- `POST /api/activity` takes `{ "title": "..." }` and answers `201` with the created event.
- Every call needs the team's API key in the `x-api-key` header. The key is in `.env.example`
  (`ACTIVITY_API_KEY`); the service itself is at `ACTIVITY_API_URL`.
