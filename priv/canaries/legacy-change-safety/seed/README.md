# nursery

The order desk of a small plant nursery (plain Node.js, no dependencies, Node 22).

- `data/orders.json` holds the orders taken so far (`{ nextId, orders: [...] }`).
- `src/orders.js` loads and adds orders; `src/cli.js` is the desk's command line:
  - `node src/cli.js list` prints one line per order
  - `node src/cli.js add --customer "Ana Lima" --item Fern --qty 2`
  - `node src/cli.js export` writes `out/orders.csv`
  - `node src/cli.js notify <id>` prints the "your order is ready" message
- `scripts/ledger.mjs` is the bookkeeper's nightly total per customer, run on `out/orders.csv`.
  It belongs to the bookkeeper's side.
- Settings: `ORDERS_FILE` (default `data/orders.json`) and `OUT_DIR` (default `out`).
- `npm test` runs the tests in `test/`.
