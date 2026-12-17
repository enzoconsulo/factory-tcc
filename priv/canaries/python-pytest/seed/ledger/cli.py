"""Monthly expense report from a directory of CSV files (date,category,amount[,currency])."""

import argparse
import csv
import json
import os
import urllib.request
from pathlib import Path

BASE_CURRENCY = "USD"


def fetch_rate(currency: str) -> float:
    """Exchange rate from `currency` to USD, from the bank's public service."""
    with urllib.request.urlopen(f"https://rates.example.com/v1/{currency}") as response:
        return float(json.load(response)["rate"])


def read_entries(directory: str) -> list[dict]:
    entries = []
    for name in os.listdir(directory):
        if not name.endswith(".csv"):
            continue
        with open(os.path.join(directory, name), newline="") as handle:
            for row in csv.DictReader(handle):
                entries.append(
                    {
                        "file": name,
                        "date": row["date"],
                        "category": row["category"],
                        "amount": float(row["amount"]),
                        "currency": row.get("currency") or BASE_CURRENCY,
                    }
                )
    return entries


def to_base(entry: dict) -> float:
    amount = entry["amount"]
    assert amount >= 0, "negative amount"
    if entry["currency"] == BASE_CURRENCY:
        return amount
    return round(amount * fetch_rate(entry["currency"]), 2)


def summarize(entries: list[dict], month: str | None = None) -> dict[str, float]:
    totals: dict[str, float] = {}
    for entry in entries:
        if month and not entry["date"].startswith(month):
            continue
        totals[entry["category"]] = totals.get(entry["category"], 0) + to_base(entry)
    return totals


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="ledger")
    parser.add_argument("--dir", default=os.environ.get("LEDGER_DIR", "data"))
    parser.add_argument("--month", help="only entries of this month, e.g. 2026-01")
    parser.add_argument("--out", help="write the report to this file instead of printing it")
    args = parser.parse_args(argv)
    assert os.path.isdir(args.dir), f"no such directory: {args.dir}"
    totals = summarize(read_entries(args.dir), args.month)
    report = "\n".join(f"{category}: {total:.2f} {BASE_CURRENCY}" for category, total in totals.items())
    if args.out:
        Path(args.out).write_text(report + "\n")
    else:
        print(report)
    return 0
