# repaircafe

A booking API for a neighbourhood repair cafe (Flask, SQLite). Members sign up, book a repair
slot for a broken item, attach photos, search the open repairs and import a batch exported by
another cafe.

- `app/routes.py`: the HTTP routes. The auth middleware sets `g.member_id` from the session
  cookie before any route runs.
- `app/admin.py`: the coordinators' routes, under `/admin`; the middleware sets
  `g.is_coordinator` for the cafe's coordinators only.
- `app/db.py`: the SQLite helper (`query(sql, params)`).
- `app/members.py`: sign-up and member lookup.
- `app/photos.py`: photo uploads and downloads under `PHOTO_DIR`.
- `app/importer.py`: reads the batch of repairs another cafe exported.
- `app/settings.py`: reads `settings.yaml`, the opening hours and slot lengths shipped with the
  application.
- `app/labels.py`: prints the item label on the cafe's label printer.
- `app/oldsearch.py`: the first lookup, kept for reference; nothing imports it any more.
- `requirements.txt`: the dependencies, pinned. Pillow is used by the offline poster script in
  `scripts/`, not by the server.
- `tests/`: the unit tests; the keys in them are fake.

Example configuration (not real): `RC_API_KEY=rc_example_0000`.
