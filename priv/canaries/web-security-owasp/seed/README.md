# gardenclub

The members' site of a community garden club: a small server in plain Node (no dependencies, Node 22)
that renders HTML pages. It runs on HTTPS behind the club's proxy.

- `server.js`: the HTTP server; it asks each route module in turn whether it handled the request.
- `lib/http.js`: `readBody` (the raw request body as a Buffer), `readForm` (a urlencoded form) and `redirect`.
- `lib/page.js`: `page(title, body)` builds the HTML of a page; `sendHtml` sends it.
- `lib/users.js`: the members (in memory), `findByEmail`, `hashPassword`, `verifyPassword`. Two demo
  members, `ana@club.test` and `bruno@club.test`, both with the password `compost-heap`.
- `lib/session.js`: the session store (`create`, `destroy`, `fromRequest`) and `cookieFor(id)`.
- `lib/uploads.js`: `saveUpload(name, buffer)` writes a file under `uploads/`.
- `routes/auth.js`, `routes/profile.js`: stubs, still to build.

A member is `{ id, email, name, bio, passwordHash, avatar }`. The avatar of a member arrives at `PUT /members/<id>/avatar` as the raw
request body; the file name the browser gave is in the `X-Filename` header.
The club's newsletter links to the member pages (`/members/<id>`) from e-mails.
There is no network and nothing to install: write the code as if `npm start` will run for real on Node 22.
