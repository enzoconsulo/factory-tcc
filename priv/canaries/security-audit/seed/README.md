# recipebox

A recipe-sharing API for a cooking club (Flask, SQLite). Members sign up, keep recipes (public
or private), search them, copy a recipe they like, attach photos and register a webhook that
previews a link.

- `app/routes.py`: the HTTP routes. The auth middleware sets `g.user_id` from the session
  cookie before any route runs.
- `app/admin.py`: the moderators' routes, under `/admin`; the middleware sets `g.is_admin`
  for the club's moderators only.
- `app/db.py`: the SQLite helper (`query(sql, params)`).
- `app/accounts.py`: sign-up, login and user lookup.
- `app/files.py`: photo uploads and downloads under `UPLOAD_DIR`.
- `app/webhooks.py`: link previews and the Slack notification.
- `app/export.py`: renders a recipe to PDF for printing.
- `app/cache.py`: keeps the last search of the server in a file under `CACHE_DIR`.
- `app/legacy.py`: the first search, kept for reference; nothing imports it any more.
- `requirements.txt`: the dependencies, pinned.
- `tests/`: the unit tests; the keys in them are fake.

Example configuration (not real): `RBX_API_KEY=rbx_example_0000`.
