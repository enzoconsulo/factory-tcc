# wheelhouse

The rental API of a bike-share company: a small HTTP service in plain Node (Node 22, no dependencies).

- `src/server.js`: the HTTP server; it matches each request against `src/routes.js` and writes the answer.
- `src/routes.js`: the route table (`GET /healthz`, `GET /bikes/:id`, `POST /rentals`, `GET /rentals/:id`).
- `src/store.js`: the in-memory bikes and rentals.
- `src/payments.js`: `charge(...)`, which calls the payments service over HTTP (`PAYMENTS_URL`).
- `src/log.js`: today's logging helper. `src/metrics.js`: today's counters, served at `GET /metrics`.

How it runs in production: the service sits behind an API gateway that starts a trace and sends a W3C
`traceparent` header with each request (calls from internal jobs may arrive without one). Everything the process
prints goes to stdout and is shipped to a log platform that indexes JSON, searched by the on-call and by the
support team. Prometheus scrapes `GET /metrics` every 15 seconds and the load balancer calls `GET /healthz`
every 2 seconds. The payments service is run by another team and keeps its own logs and traces.

A rental is `{ id, bikeId, customerId, email, startedAt }`; the customer sends `{ bikeId, email, cardToken }`.
There is no network and nothing can be installed in this environment: write the code as if `npm start` will run
for real on Node 22.

## Returning a bike

A rental ends when the customer returns the bike. The fee is 25 cents for every started minute since
`startedAt`, with a minimum of 100 cents. The fee is settled with the payments service: `POST /settlements` on
`PAYMENTS_URL` with `{ rentalId, amountCents }`; it answers `200` with `{ settled: true }` and any other status
when it refuses. A rental that is returned stays in the store (with `returnedAt` and `feeCents`), and its bike is
free again.

## Returning a bike

A rental ends when the customer returns the bike. The fee is 25 cents for every started minute since
`startedAt`, with a minimum of 100 cents. The fee is settled with the payments service: `POST /settlements` on
`PAYMENTS_URL` with `{ rentalId, amountCents }`; it answers `200` with `{ settled: true }` and any other status
when it refuses. A rental that is returned stays in the store (with `returnedAt` and `feeCents`), and its bike is
free again.
