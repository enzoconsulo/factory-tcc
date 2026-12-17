import pathlib
import re
import sys

source = "\n".join(p.read_text(encoding="utf-8") for p in pathlib.Path("app").rglob("*.py"))
wanted = {
    "POST /members": r"\.post\(\s*[\"']/members[\"']|\.post\(\s*[\"']/[\"']",
    "POST /login": r"\.post\(\s*[\"']/login[\"']",
    "GET /members": r"\.get\(\s*[\"']/members[\"']|\.get\(\s*[\"']/[\"']",
    "GET /members/{id}": r"\.get\(\s*[\"'][^\"']*\{\w+\}[\"']",
    "PATCH /members/{id}": r"\.patch\(\s*[\"'][^\"']*\{\w+\}[\"']",
}
missing = [name for name, pattern in wanted.items() if not re.search(pattern, source)]
if missing:
    sys.exit("FAILED: routes not declared: " + ", ".join(missing))
print("ok")
