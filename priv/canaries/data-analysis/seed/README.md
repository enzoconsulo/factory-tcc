# corner-shop

Sales reports for a corner shop that sells on its own website. The shop is in Chicago and its
days and weeks are the ones on the wall clock there: `America/Chicago`.

- `report.py`: the report. `python report.py` reads the two CSV files and prints the revenue per
  region. Output files go in `out/`.
- `data/orders.csv`: one line per order (`order_id`, `customer_id`, `placed_at` with the UTC
  offset the website recorded, `amount` in US dollars, `status`).
- `data/customers.csv`: the customer list exported from the shop's address book (`customer_id`,
  `name`, `zip`, `region`). Never edit the files in `data/`; they are exports.
- `requirements.txt`: the Python dependencies.

Weeks are ISO weeks (Monday first). Orders with status `cancelled` are not revenue.
