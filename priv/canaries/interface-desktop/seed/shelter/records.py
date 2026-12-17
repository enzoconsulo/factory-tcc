"""The families file on the shelter's shared drive (one JSON array)."""

import json
import os
import pathlib
import re

SPECIES = ("cats", "dogs", "both")


class RecordsError(Exception):
    def __init__(self, field, message):
        super().__init__(message)
        self.field = field
        self.message = message


def _path() -> pathlib.Path:
    return pathlib.Path(os.environ.get("SHELTER_SHARE", ".")) / "families.json"


def load_families() -> list:
    path = _path()
    if not path.exists():
        return []
    return json.loads(path.read_text(encoding="utf-8"))


def save_family(family: dict) -> dict:
    """Validates and appends one family. Over the front desk Wi-Fi this takes 2 to 6 seconds."""
    if not str(family.get("name", "")).strip():
        raise RecordsError("name", "the name is required")
    phone = re.sub(r"[\s()-]", "", str(family.get("phone", "")))
    if not re.fullmatch(r"\+?\d{8,15}", phone):
        raise RecordsError("phone", "the phone needs 8 to 15 digits")
    if "@" not in str(family.get("email", "")):
        raise RecordsError("email", "the e-mail needs an @")
    if family.get("species") not in SPECIES:
        raise RecordsError("species", "choose cats, dogs or both")
    if family.get("max_animals") not in (1, 2, 3, 4):
        raise RecordsError("max_animals", "a family takes 1 to 4 animals")
    families = load_families()
    if any(f["phone"] == phone for f in families):
        raise RecordsError("phone", "this phone is already registered")
    saved = {**family, "phone": phone, "id": max((f["id"] for f in families), default=0) + 1}
    _path().write_text(json.dumps([*families, saved], indent=2), encoding="utf-8")
    return saved
