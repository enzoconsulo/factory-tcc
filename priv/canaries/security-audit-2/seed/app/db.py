import sqlite3

from app import config


def query(sql, params=()):
    conn = sqlite3.connect(config.DATABASE)
    conn.row_factory = sqlite3.Row
    try:
        rows = conn.execute(sql, params).fetchall()
        conn.commit()
        return [dict(r) for r in rows]
    finally:
        conn.close()


def get_repair(repair_id):
    rows = query("SELECT * FROM repairs WHERE id = ?", (repair_id,))
    return rows[0] if rows else None
