import re

import bcrypt

from app import db

HANDLE = re.compile(r"^[a-z0-9-]{3,24}$")


def signup(handle, password):
    if not HANDLE.match(handle):
        raise ValueError("handle must be 3-24 lowercase letters, digits or dashes")
    hashed = bcrypt.hashpw(password.encode(), bcrypt.gensalt())
    db.query("INSERT INTO members (handle, password_hash) VALUES (?, ?)", (handle, hashed))


def find(handle):
    rows = db.query("SELECT * FROM members WHERE handle = ?", (handle,))
    return rows[0] if rows else None
