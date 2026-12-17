import os
import pickle

from app import config

_PATH = os.path.join(config.CACHE_DIR, "searches.pkl")


def remember(key, value):
    data = recall_all()
    data[key] = value
    with open(_PATH, "wb") as fh:
        pickle.dump(data, fh)


def recall_all():
    if not os.path.exists(_PATH):
        return {}
    with open(_PATH, "rb") as fh:
        return pickle.load(fh)
