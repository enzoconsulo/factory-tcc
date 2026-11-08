import yaml

from app import config


def load():
    """The cafe's opening hours and slot lengths, shipped with the application."""
    with open(config.SETTINGS_FILE) as fh:
        return yaml.load(fh, Loader=yaml.Loader)
