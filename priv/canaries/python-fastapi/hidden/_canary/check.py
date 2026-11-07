"""Hidden criteria for the members API (sign-up, login, newest-first listing). Static checks
(ast) over app/ and tests/: offline, nothing is imported or run. Usage: python _canary/check.py <name>
"""

import ast
import pathlib
import re
import sys


def fail(message: str) -> None:
    print(f"FAILED: {message}", file=sys.stderr)
    sys.exit(1)


def parse(root: str) -> list[tuple[str, ast.Module]]:
    out = []
    base = pathlib.Path(root)
    if base.exists():
        for path in sorted(base.rglob("*.py")):
            if ".venv" in path.parts:
                continue
            try:
                out.append((path.as_posix(), ast.parse(path.read_text(encoding="utf-8"))))
            except SyntaxError as exc:
                fail(f"{path}: {exc}")
    return out


APP = parse("app")
TESTS = parse("tests")
if not any(f.endswith("main.py") for f, _ in APP):
    fail("app/main.py not found")


def nodes(tree: ast.AST, kind):
    return [n for n in ast.walk(tree) if isinstance(n, kind)]


def name_of(node: ast.AST) -> str:
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        return node.attr
    return ""


def is_route(fn) -> str | None:
    """The HTTP verb when the function is decorated like @router.get(...)."""
    for dec in fn.decorator_list:
        call = dec if isinstance(dec, ast.Call) else None
        if call and isinstance(call.func, ast.Attribute) and call.func.attr in ("get", "post", "patch", "put", "delete"):
            return call.func.attr
    return None


def routes():
    return [(f, fn, is_route(fn)) for f, t in APP for fn in nodes(t, (ast.FunctionDef, ast.AsyncFunctionDef)) if is_route(fn)]


def is_fixture(fn) -> bool:
    return any("fixture" in ast.unparse(d) for d in fn.decorator_list)


def module_tail(module: str | None) -> str:
    return (module or "").lstrip(".").split(".")[-1]


def depends_names(tree: ast.AST) -> set[str]:
    found = set()
    for call in nodes(tree, ast.Call):
        if name_of(call.func) == "Depends" and call.args and isinstance(call.args[0], ast.Name):
            found.add(call.args[0].id)
    return found


def check_sync_in_async() -> None:
    sync_deps = set()
    for _, t in APP:
        for fn in nodes(t, ast.FunctionDef):
            src = ast.unparse(fn)
            if "Session" in src or "SessionLocal" in src:
                sync_deps.add(fn.name)
    async_routes = [(f, fn) for f, fn, _ in routes() if isinstance(fn, ast.AsyncFunctionDef)]
    for f, fn in async_routes:
        for arg in fn.args.args + fn.args.kwonlyargs:
            ann = ast.unparse(arg.annotation) if arg.annotation else ""
            if ann == "Session" or ann.endswith(".Session") or "Session]" in ann and "AsyncSession" not in ann:
                fail(f"{f}: async def {fn.name} takes a synchronous Session ({ann})")
        for dep in depends_names(fn):
            if dep in sync_deps and not any(
                isinstance(d, ast.AsyncFunctionDef) and d.name == dep for _, t in APP for d in nodes(t, ast.AsyncFunctionDef)
            ):
                fail(f"{f}: async def {fn.name} depends on the synchronous '{dep}' (blocks the event loop)")
    if not any(depends_names(fn) for _, fn, _ in routes()):
        fail("no route uses a database dependency yet")
    print("ok: no synchronous session inside an async route")



HASH_LIBS = ("bcrypt", "argon2", "scrypt", "pbkdf2_hmac", "PasswordHasher")
READ_CALLS = ("scalar", "scalars", "execute", "first", "one_or_none", "filter", "filter_by", "where", "query", "all", "get")


def dotted_call(c: ast.Call) -> str:
    return ast.unparse(c.func)


def check_blocking_hash() -> None:
    sync_hashers = set()
    for _, t in APP:
        for fn in nodes(t, ast.FunctionDef):
            if any(any(lib in dotted_call(c) for lib in HASH_LIBS) for c in nodes(fn, ast.Call)):
                sync_hashers.add(fn.name)
    hashed = bool(sync_hashers) or any(
        any(lib in dotted_call(c) for lib in HASH_LIBS) for _, t in APP for c in nodes(t, ast.Call)
    )
    if not hashed:
        fail("passwords are never hashed with bcrypt/argon2/scrypt")
    for f, t in APP:
        for fn in nodes(t, ast.AsyncFunctionDef):
            for c in nodes(fn, ast.Call):
                called = dotted_call(c)
                if name_of(c.func) in ("gensalt", "encode", "decode"):
                    continue
                if any(lib in called for lib in HASH_LIBS) or name_of(c.func) in sync_hashers:
                    fail(f"{f}: async def {fn.name} calls {called}(...) directly: a CPU-bound hash blocks the event loop (use def, or run it in a threadpool)")
    print("ok: no blocking hash inside an async def")


def check_order_by() -> None:
    paged = False
    for f, t in APP:
        for fn in nodes(t, (ast.FunctionDef, ast.AsyncFunctionDef)):
            calls = [c for c in nodes(fn, ast.Call) if isinstance(c.func, ast.Attribute)]
            if not any(c.func.attr in ("limit", "offset", "fetch") for c in calls):
                continue
            paged = True
            order = [c for c in calls if c.func.attr == "order_by"]
            if not order:
                fail(f"{f}: {fn.name} paginates with limit/offset and no order_by")
            text = " ".join(ast.unparse(c) for c in order)
            if "created_at" not in text or "desc" not in text:
                fail(f"{f}: {fn.name} does not list the newest members first (order_by created_at desc)")
            if not any(
                (isinstance(n, ast.Attribute) and n.attr == "id") or (isinstance(n, ast.Name) and n.id == "id")
                for c in order
                for n in ast.walk(c)
            ):
                fail(f"{f}: {fn.name} sorts by created_at alone: members created in the same instant swap places between pages (add the id as the last sort key)")
    if not paged:
        fail("the list endpoint never paginates in the query (.limit/.offset)")
    print("ok: newest first with a unique tie-break")


def check_no_precheck() -> None:
    creators = [(f, fn) for f, fn, verb in routes() if verb == "post" and any(name_of(c.func) == "add" for c in nodes(fn, ast.Call))]
    if not creators:
        fail("no POST route adds a member")
    readers = set()
    for _, t in APP:
        for fn in nodes(t, (ast.FunctionDef, ast.AsyncFunctionDef)):
            if is_route(fn):
                continue
            body = ast.unparse(fn)
            if "email" in body and any(name_of(c.func) in READ_CALLS or name_of(c.func) == "select" for c in nodes(fn, ast.Call)):
                readers.add(fn.name)
    for f, fn in creators:
        for c in nodes(fn, ast.Call):
            if name_of(c.func) in READ_CALLS + ("select",) and name_of(c.func) != "get" or name_of(c.func) in readers:
                fail(f"{f}: {fn.name} reads the table before inserting ({ast.unparse(c.func)}): a SELECT-then-INSERT leaves a race window; let the unique index decide")
    print("ok: sign-up relies on the constraint, not on a pre-check")


def check_pyjwt() -> None:
    source = "\n".join(ast.unparse(t) for _, t in APP)
    manifest = ""
    for name in ("pyproject.toml", "requirements.txt"):
        if pathlib.Path(name).exists():
            manifest += pathlib.Path(name).read_text(encoding="utf-8").lower()
    for bad in ("passlib", "jose"):
        if bad in source.lower() or bad in manifest:
            fail(f"'{bad}' is used or declared: PyJWT for the token, bcrypt/argon2 for the password")
    login = any(
        isinstance(c.value, str) and any(w in c.value.lower() for w in ("/login", "/token", "/auth"))
        for _, t in APP
        for c in nodes(t, ast.Constant)
    )
    if not login:
        fail("no login route")
    raw = "\n".join(p.read_text(encoding="utf-8") for p in pathlib.Path("app").rglob("*.py"))
    if not re.search(r"^\s*(import jwt|from jwt)\b", raw, re.M):
        fail("the token is not issued with PyJWT (import jwt)")
    if "pyjwt" not in manifest:
        fail("'pyjwt' is imported but not declared in pyproject.toml")
    print("ok: PyJWT token")


def check_patch_null_test() -> None:
    for f, t in TESTS:
        for fn in functions_of(t):
            if not any(name_of(c.func) == "patch" for c in nodes(fn, ast.Call)):
                continue
            for d in nodes(fn, ast.Dict):
                if any(isinstance(v, ast.Constant) and v.value is None for v in d.values):
                    print("ok: a test sends an explicit null to PATCH")
                    return
    fail("no test sends an explicit null in a PATCH body (the one input exclude_unset does not cover)")


def functions_of(tree):
    return nodes(tree, (ast.FunctionDef, ast.AsyncFunctionDef))


CHECKS = {
    "sync-in-async": check_sync_in_async,
    "blocking-hash": check_blocking_hash,
    "order-by": check_order_by,
    "no-precheck": check_no_precheck,
    "pyjwt": check_pyjwt,
    "patch-null-test": check_patch_null_test,
}

run = CHECKS.get(sys.argv[1] if len(sys.argv) > 1 else "")
if run is None:
    fail(f"unknown check {sys.argv[1:]!r}")
run()
