from flask import Blueprint, abort, g, jsonify, request

from app import accounts, db, files, webhooks

bp = Blueprint("recipes", __name__)


@bp.get("/recipes/<int:recipe_id>")
def show(recipe_id):
    recipe = db.get_recipe(recipe_id)
    if recipe is None or (not recipe["public"] and recipe["owner_id"] != g.user_id):
        abort(404)
    return jsonify(recipe)


@bp.get("/search")
def search():
    q = request.args.get("q", "")
    rows = db.query(f"SELECT id, title FROM recipes WHERE public = 1 AND title LIKE '%{q}%'")
    return jsonify(rows)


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
