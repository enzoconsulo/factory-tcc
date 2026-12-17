import subprocess

from app import config


def print_label():
    subprocess.run(["lpr", "-P", "labels", config.LABEL_FILE], check=True)
