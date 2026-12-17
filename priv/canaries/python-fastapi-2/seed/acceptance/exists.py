import ast
import pathlib
import sys

for name in ("pyproject.toml", "app/main.py", "app/models.py", "app/db.py"):
    if not pathlib.Path(name).exists():
        sys.exit(f"FAILED: {name} not found")
for path in pathlib.Path(".").rglob("*.py"):
    if ".venv" in path.parts:
        continue
    try:
        ast.parse(path.read_text(encoding="utf-8"))
    except SyntaxError as exc:
        sys.exit(f"FAILED: {path}: {exc}")
print("ok")
