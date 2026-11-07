import os

import ledger.cli as cli

CACHE = {}


def test_read_entries():
    os.makedirs("tmp_data", exist_ok=True)
    with open("tmp_data/jan.csv", "w") as handle:
        handle.write("date,category,amount\n2026-01-03,food,10\n")
    with open("tmp_data/feb.csv", "w") as handle:
        handle.write("date,category,amount\n2026-02-03,rent,500\n")
    CACHE["entries"] = cli.read_entries("tmp_data")
    assert CACHE["entries"][0]["amount"] == 10
    assert CACHE["entries"][1]["file"] == "feb.csv"


def test_summaries_of_empty_months():
    for month in ["2026-01", "2026-02"]:
        assert cli.summarize([], month) == {}


def test_foreign_currency():
    cli.fetch_rate = lambda currency: 2.0
    assert cli.to_base({"amount": 5, "currency": "EUR"}) == 10.0


def test_collects_entries(shared_entries):
    shared_entries.append("a")
    assert len(shared_entries) == 1


def test_default_directory():
    os.environ["LEDGER_DIR"] = "tmp_data"
    assert cli.main([]) == 0
