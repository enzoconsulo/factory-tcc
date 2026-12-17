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


def get_recipe(recipe_id):
    rows = query("SELECT * FROM recipes WHERE id = ?", (recipe_id,))
    return rows[0] if rows else None


def copy_recipe(recipe_id, new_owner_id):
    rows = query(
        "INSERT INTO recipes (owner_id, title, body, public) "
        "SELECT ?, title, body, 0 FROM recipes WHERE id = ? RETURNING id",
        (new_owner_id, recipe_id),
    )
    return rows[0]["id"] if rows else None
