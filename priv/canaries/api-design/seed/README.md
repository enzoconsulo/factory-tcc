# roomdesk

The room desk of a community centre: a small HTTP API in plain Node (no dependencies, Node 22).

- `server.js`: the HTTP server; it asks each route module in turn whether it handled the request.
- `lib/http.js`: `readJson`, `send` and `fail`, the helpers every route uses.
- `lib/auth.js`: `currentUser(req)` reads `Authorization: Bearer <token>` and returns the member.
- `lib/store.js`: the in-memory rooms and bookings, and `newId()`.
- `routes/rooms.js`: the rooms (list, rename); done and in use.
- `routes/bookings.js`: the bookings; a stub, still to build.

A booking is `{ id, roomId, ownerId, date, createdAt }`. There is no network and nothing to install:
write the code as if `npm start` will run for real on Node 22.
