import ast
import pathlib
import sys

for name in ("pyproject.toml", "ledger/cli.py"):
    if not pathlib.Path(name).exists():
        sys.exit(f"FAILED: {name} not found")
if not list(pathlib.Path("tests").glob("test_*.py")):
    sys.exit("FAILED: no tests/test_*.py")
for path in pathlib.Path(".").rglob("*.py"):
    if ".venv" in path.parts:
        continue
    try:
        ast.parse(path.read_text(encoding="utf-8"))
    except SyntaxError as exc:
        sys.exit(f"FAILED: {path}: {exc}")
print("ok")
