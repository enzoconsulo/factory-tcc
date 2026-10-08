# GUIDE

## Database

When `mix test` fails with connection refused, the database is not up: start it with the
`up` script and wait for `pg_isready`. Writing `localhost` or the IP makes no practical
difference: if IPv6 is refused the client falls back to IPv4 on its own.

If the start script reports a failure but the server process appears shortly after, the
server was still syncing data directory after an unclean shutdown; wait and check again.

## Lint

Credo reports "Found a TODO tag" when a Portuguese sentence uses the word "todo" (meaning
"all"); reword the sentence. "File is using windows line endings" means the file was saved
with CRLF; convert it to LF.

## Build

A permission-denied warning about creating a link during `mix compile` comes from Phoenix
colocated assets trying to create a symlink on Windows; it is harmless.

## Capacity

Agents that fit at the same time on a machine with 8 GB of RAM — builder: 2, verifier: 1, reviewer: 1.
