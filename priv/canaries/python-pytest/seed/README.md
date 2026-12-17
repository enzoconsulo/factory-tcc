# ledger

A small CLI that turns a directory of CSV expense files into a per-category report.

    python -m ledger --dir data --month 2026-01
    python -m ledger --out report.txt

The directory defaults to `$LEDGER_DIR`, then `data`. Amounts in another currency are converted to
USD with the rate from the bank's service (`ledger.cli.fetch_rate`). Set up with `pip install -r requirements.txt`, then run the tests with `pytest`.
