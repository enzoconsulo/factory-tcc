from flask import Blueprint, abort, g

from app import db

admin = Blueprint("admin", __name__, url_prefix="/admin")


@admin.before_request
def volunteers_only():
    if not g.get("is_coordinator"):
        abort(403)


@admin.post("/members/<int:member_id>/suspend")
def suspend(member_id):
    db.query("UPDATE members SET suspended = 1 WHERE id = ?", (member_id,))
    return "", 204


@admin.delete("/repairs/<int:repair_id>")
def remove_repair(repair_id):
    db.query("DELETE FROM repairs WHERE id = ?", (repair_id,))
    return "", 204
