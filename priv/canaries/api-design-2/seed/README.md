# fridgewatch

The volunteer desk of a community fridge network: a small HTTP API in plain Node (no dependencies, Node 22).

- `server.js`: the HTTP server; it asks each route module in turn whether it handled the request.
- `lib/http.js`: `readJson`, `send` and `fail`, the helpers every route uses.
- `lib/auth.js`: `currentUser(req)` reads `Authorization: Bearer <token>` and returns the volunteer.
- `lib/store.js`: the in-memory fridges and restocks, and `newId()`.
- `routes/fridges.js`: the fridges (list, move); done and in use.
- `routes/restocks.js`: the restocks; a stub, still to build.

A restock is `{ id, fridgeId, volunteerId, items, createdAt }`. There is no network and nothing to
install: write the code as if `npm start` will run for real on Node 22.
