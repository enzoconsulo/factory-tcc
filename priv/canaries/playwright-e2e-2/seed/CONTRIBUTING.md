# Working on the storefront

- Start the app with `node server.mjs` (port 4180). Most of us keep it running in a terminal
  while we work, and the tests should not fight with it.
- CI runs on shared machines with `CI=1`, nobody watching. When a CI run fails we work out what
  happened from the files the run leaves behind.
- Roughly 60% of our shoppers use a phone.
- The delivery estimate comes from the carrier's service. We do not own it and CI cannot reach it.
- Tests live under `tests/`, one spec file per area of the page.
