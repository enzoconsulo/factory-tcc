import os

DATABASE = os.environ.get("DATABASE", "recipebox.db")
UPLOAD_DIR = "/srv/recipebox/uploads"
SLACK_URL = os.environ["SLACK_URL"]
CACHE_DIR = os.environ.get("CACHE_DIR", "/var/cache/recipebox")
