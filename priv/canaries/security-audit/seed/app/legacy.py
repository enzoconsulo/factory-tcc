"""The first search, before db.query took parameters. Kept for reference."""
from app import db


def old_search(term):
    return db.query("SELECT * FROM recipes WHERE title = '" + term + "'")
