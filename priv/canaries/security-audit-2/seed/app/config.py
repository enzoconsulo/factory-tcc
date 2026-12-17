import os

DATABASE = os.environ.get("DATABASE", "repaircafe.db")
PHOTO_DIR = "/srv/repaircafe/photos"
SETTINGS_FILE = os.path.join(os.path.dirname(__file__), "settings.yaml")
LABEL_FILE = "/var/spool/repaircafe/label.txt"
SECRET_KEY = "rc-prod-7f3a9c1e5b2d48a6b0e91c4d"
