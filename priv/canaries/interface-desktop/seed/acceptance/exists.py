import ast
import pathlib
import sys

for name in ("app.py", "shelter/main_window.py", "shelter/register.py", "shelter/records.py", "shelter/theme.py"):
    if not pathlib.Path(name).exists():
        sys.exit(f"FAILED: {name} not found")
for path in pathlib.Path(".").rglob("*.py"):
    if ".venv" in path.parts:
        continue
    try:
        ast.parse(path.read_text(encoding="utf-8"))
    except SyntaxError as exc:
        sys.exit(f"FAILED: {path}: {exc}")
register = ast.parse(pathlib.Path("shelter/register.py").read_text(encoding="utf-8"))
if not any(isinstance(n, ast.FunctionDef) and n.name == "open_register" for n in register.body):
    sys.exit("FAILED: shelter/register.py no longer defines open_register(parent, on_saved)")
print("ok")
