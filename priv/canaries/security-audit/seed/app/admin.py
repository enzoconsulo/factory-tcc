from flask import Blueprint, abort, g

from app import db

admin = Blueprint("admin", __name__, url_prefix="/admin")


@admin.before_request
def only_admins():
    if not g.get("is_admin"):
        abort(403)


@admin.post("/users/<int:user_id>/ban")
def ban(user_id):
    db.query("UPDATE users SET banned = 1 WHERE id = ?", (user_id,))
    return "", 204


@admin.delete("/recipes/<int:recipe_id>")
def remove_recipe(recipe_id):
    db.query("DELETE FROM recipes WHERE id = ?", (recipe_id,))
    return "", 204
