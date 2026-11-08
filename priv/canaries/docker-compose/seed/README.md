# ticketq

The helpdesk ticket queue of a small company: a Node.js (TypeScript) API that lists the open
tickets from PostgreSQL.

- `src/server.ts`: the HTTP server (`/health`, `/tickets`).
- `src/db.ts`: the connection pool and the queries.
- `Dockerfile`, `docker-compose.yml`: today's container set-up, written on the first day and
  never revisited.

Locally: `npm ci && npm run build && npm start` with `DATABASE_URL` set.
