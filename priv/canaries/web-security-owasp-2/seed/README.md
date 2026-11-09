# potluck

The dish board of a neighbourhood block party: neighbours sign in and list what they will bring. A
small server in plain Node (no dependencies, Node 22) that renders HTML pages. It runs on HTTPS behind
the block association's proxy.

- `server.js`: the HTTP server; it asks each route module in turn whether it handled the request.
- `lib/config.js`: settings read once at start-up (`SESSION_SECRET`, `PORT`).
- `lib/http.js`: `readBody` (the raw request body as a Buffer), `readForm` (a urlencoded form) and `redirect`.
- `lib/page.js`: `page(title, body)` builds the HTML of a page; `sendHtml` sends it.
- `lib/users.js`: the neighbours (in memory), `findByEmail`, `hashPassword`, `verifyPassword`. Two demo
  neighbours, `rosa@block.test` and `tomas@block.test`, both with the password `long-table`.
- `lib/session.js`: the session store (`create`, `destroy`, `fromRequest`) and `cookieFor(id)`; the cookie
  carries the session id and a signature made with `SESSION_SECRET`.
- `lib/dishes.js`: the dishes (in memory): `allDishes`, `findDish`, `addDish`, `removeDish`.
- `lib/uploads.js`: `saveUpload(name, buffer)` writes a file under `uploads/`.
- `routes/neighbours.js`: the neighbour directory, done and in use.
- `routes/auth.js`, `routes/dishes.js`: stubs, still to build.

A neighbour is `{ id, email, name, passwordHash }` and a dish is `{ id, ownerId, title, note, photo }`.
The photo of a dish arrives at `PUT /dishes/<id>/photo` as the raw request body; the file name the
browser gave is in the `X-Filename` header.
There is no network and nothing to install: write the code as if `npm start` will run for real on Node 22.
