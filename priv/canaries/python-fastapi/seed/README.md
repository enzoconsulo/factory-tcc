# Members API

A FastAPI starter for a community club's membership service. `app/db.py` holds the database
setup (SQLAlchemy 2.0, SQLite for now), `app/models.py` the `Member` table and `app/main.py` the
application. Dependencies are declared in `pyproject.toml` (managed with `uv`; `uv run pytest`).
