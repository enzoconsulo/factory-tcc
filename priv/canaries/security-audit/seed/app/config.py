import os

DATABASE = os.environ.get("DATABASE", "recipebox.db")
UPLOAD_DIR = "/srv/recipebox/uploads"
SLACK_URL = os.environ["SLACK_URL"]
