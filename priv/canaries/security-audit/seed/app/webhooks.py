import requests

from app import config


def fetch_preview(url):
    resp = requests.get(url, timeout=5)
    return {"status": resp.status_code, "title": resp.text[:200]}


def notify_slack(text):
    requests.post(config.SLACK_URL, json={"text": text}, timeout=5)
