"""The first lookup, before db.query took parameters. Kept for reference."""
from app import db


def find_item(term):
    return db.query("SELECT * FROM repairs WHERE item = '" + term + "'")
