import re

import bcrypt

from app import db

USERNAME = re.compile(r"^[a-z0-9_]{3,20}$")


def signup(username, password):
    if not USERNAME.match(username):
        raise ValueError("username must be 3-20 lowercase letters, digits or underscores")
    hashed = bcrypt.hashpw(password.encode(), bcrypt.gensalt())
    db.query("INSERT INTO users (username, password_hash) VALUES (?, ?)", (username, hashed))


def find(username):
    rows = db.query("SELECT * FROM users WHERE username = ?", (username,))
    return rows[0] if rows else None
