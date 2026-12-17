# uptime

A tiny uptime watcher for the web pages a small studio runs: the list of pages to watch, a
server that publishes it and a command line to look at it.

- `src/targets.js`: the pages to watch (`name` and `url`).
- `src/server.js`: `createServer()` builds the HTTP server; `GET /targets` lists the pages.
- `src/cli.js`: `node src/cli.js list` prints the pages.
- `test/server.test.js`: the server test.

Run it with `npm start` (port 3000) and test it with `npm test`.
