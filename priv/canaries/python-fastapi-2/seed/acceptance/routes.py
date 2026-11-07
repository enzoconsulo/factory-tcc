import pathlib
import re
import sys

source = "\n".join(p.read_text(encoding="utf-8") for p in pathlib.Path("app").rglob("*.py"))
wanted = {
    "POST /borrowers": r"\.post\(\s*[\"']/borrowers[\"']|\.post\(\s*[\"']/[\"']",
    "POST /sessions": r"\.post\(\s*[\"']/sessions[\"']",
    "GET /borrowers": r"\.get\(\s*[\"']/borrowers[\"']|\.get\(\s*[\"']/[\"']",
    "GET /borrowers/{id}": r"\.get\(\s*[\"'][^\"']*\{\w+\}[\"']",
    "PATCH /borrowers/{id}": r"\.patch\(\s*[\"'][^\"']*\{\w+\}[\"']",
}
missing = [name for name, pattern in wanted.items() if not re.search(pattern, source)]
if missing:
    sys.exit("FAILED: routes not declared: " + ", ".join(missing))
print("ok")
