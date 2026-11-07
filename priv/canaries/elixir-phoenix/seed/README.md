# Pantry

Stock desk of a food bank: what is on the shelves, what expired, and the CSV the volunteers print
on Fridays. Elixir and Phoenix LiveView, no database (the stock lives in one process).

- `lib/pantry/stock.ex`: the process that holds the items, sweeps expired ones on a timer and
  adds items from a supplier.
- `lib/pantry/supplier.ex`: the supplier service (stubbed here).
- `lib/pantry/report.ex`: writes the stock CSV to the configured directory.
- `lib/pantry_web/live/stock_live.ex`: the `/stock` page.

CI runs `mix test`. Some of the tests in `test/` are flaky there (another order, a busy port,
leftover files).
