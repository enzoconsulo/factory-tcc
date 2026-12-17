import os

from werkzeug.utils import secure_filename

from app import config


def save_upload(storage):
    name = secure_filename(storage.filename)
    storage.save(os.path.join(config.UPLOAD_DIR, name))
    return name


def read_upload(name):
    path = os.path.join(config.UPLOAD_DIR, name)
    with open(path, "rb") as fh:
        return fh.read()
