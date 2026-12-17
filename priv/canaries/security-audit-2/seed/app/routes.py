from flask import Blueprint, abort, g, jsonify, request

from app import db, importer, members, photos

bp = Blueprint("repairs", __name__)

ORDERS = {"day": "day", "newest": "id DESC", "volunteer": "volunteer"}


@bp.get("/repairs/<int:repair_id>")
def show(repair_id):
    repair = db.get_repair(repair_id)
    if repair is None or repair["member_id"] != g.member_id:
        abort(404)
    return jsonify(repair)


@bp.get("/slots")
def slots():
    order = ORDERS.get(request.args.get("order"), "day")
    return jsonify(db.query(f"SELECT id, day, volunteer FROM slots ORDER BY {order}"))


@bp.get("/repairs/find")
def find():
    item = request.args.get("item", "")
    rows = db.query(f"SELECT id, item, status FROM repairs WHERE status = 'open' AND item LIKE '%{item}%'")
    return jsonify(rows)


@bp.post("/repairs/<int:repair_id>/cancel")
def cancel(repair_id):
    db.query("UPDATE repairs SET status = 'cancelled' WHERE id = ?", (repair_id,))
    return "", 204


@bp.get("/photos/<path:name>")
def photo(name):
    return photos.read_photo(name)


@bp.post("/repairs/import")
def import_batch():
    return jsonify({"imported": importer.load_batch(request.data)})


@bp.get("/m/<handle>")
def profile(handle):
    member = members.find(handle)
    if member is None:
        abort(404)
    return f"<h1>{member['handle']}</h1>"
