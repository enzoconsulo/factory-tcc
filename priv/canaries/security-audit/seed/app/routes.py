from flask import Blueprint, abort, g, jsonify, request

from app import accounts, cache, db, files, webhooks

bp = Blueprint("recipes", __name__)

SORTS = {"title": "title", "newest": "id DESC", "oldest": "id"}


@bp.get("/recipes/<int:recipe_id>")
def show(recipe_id):
    recipe = db.get_recipe(recipe_id)
    if recipe is None or (not recipe["public"] and recipe["owner_id"] != g.user_id):
        abort(404)
    return jsonify(recipe)


@bp.get("/recipes")
def index():
    order = SORTS.get(request.args.get("sort"), "id DESC")
    rows = db.query(f"SELECT id, title FROM recipes WHERE public = 1 ORDER BY {order}")
    return jsonify(rows)


@bp.get("/search")
def search():
    q = request.args.get("q", "")
    rows = db.query(f"SELECT id, title FROM recipes WHERE public = 1 AND title LIKE '%{q}%'")
    cache.remember("last_search", rows)
    return jsonify(rows)


@bp.post("/recipes/<int:recipe_id>/copy")
def copy(recipe_id):
    new_id = db.copy_recipe(recipe_id, g.user_id)
    return jsonify({"id": new_id}), 201


@bp.delete("/recipes/<int:recipe_id>")
def delete(recipe_id):
    db.query("DELETE FROM recipes WHERE id = ?", (recipe_id,))
    return "", 204


@bp.get("/files")
def download():
    name = request.args["name"]
    return files.read_upload(name)


@bp.post("/webhooks/preview")
def preview():
    return jsonify(webhooks.fetch_preview(request.json["url"]))


@bp.get("/u/<username>")
def profile(username):
    user = accounts.find(username)
    if user is None:
        abort(404)
    return f"<h1>{user['username']}</h1>"
