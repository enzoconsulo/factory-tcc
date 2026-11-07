# Working on the showcase

- Start the app with `node server.mjs` (port 4173). Most of us leave it running in a terminal
  while we work.
- CI runs on shared machines with `CI=1`, no one watching. When a CI run fails we diagnose it
  from the files the run leaves behind.
- About half of our visitors are on phones.
- The rate box shows a quote from a partner's service. We do not own it and it is not reachable
  from CI.
- Tests live under `tests/`, one spec file per area of the page.
