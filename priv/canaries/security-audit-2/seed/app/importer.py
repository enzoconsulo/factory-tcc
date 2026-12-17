import yaml

from app import db


def load_batch(raw):
    """Reads a batch of repairs a member exported from another cafe."""
    batch = yaml.load(raw, Loader=yaml.Loader)
    for item in batch["repairs"]:
        db.query("INSERT INTO repairs (member_id, item, status) VALUES (?, ?, 'open')", (item["member_id"], item["item"]))
    return len(batch["repairs"])
