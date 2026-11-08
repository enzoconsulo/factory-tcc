# ticketq

The helpdesk ticket queue of a small company: a Node.js (TypeScript) API that lists the open
tickets from PostgreSQL, plus a worker that closes the tickets nobody touched for 30 days.

- `src/server.ts`: the HTTP server (`/health`, `/tickets`).
- `src/worker.ts`: the stale-ticket worker (`node dist/worker.js`).
- `src/db.ts`: the connection pool and the queries.
- `Dockerfile`, `docker-compose.yml`: today's container set-up, written on the first day, patched
  since and never revisited. `adminer` is there so support can look at the data.
- `.env`, `.env.local`: the developers' local files; they hold local-only values.

Locally: `npm ci && npm run build && npm start` with `DATABASE_URL` set.
