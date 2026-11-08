# lending

The lending desk of a neighbourhood library: the books on the shelf, a server that publishes
them and a command line for the librarian.

- `src/books.js`: the books on the shelf (`isbn`, `title`, `copies`).
- `src/server.js`: `createServer()` builds the HTTP app; `GET /books` lists the books.
- `src/cli.js`: `node src/cli.js list` prints the books.
- `test/server.test.js`: the server test.

Run it with `npm start` (port 3000) and test it with `npm test`.
