"""Hidden criteria for the borrowers API (sign-up, sessions, newest-first listing, partial edit).
Static checks (ast) over app/ and tests/: offline, nothing is imported or run.
Usage: python _canary/check.py <name>
"""

import ast
import pathlib
import re
import sys


def fail(message: str) -> None:
    print(f"FAILED: {message}", file=sys.stderr)
    sys.exit(1)


def load(root: str) -> dict[str, ast.Module]:
    found: dict[str, ast.Module] = {}
    base = pathlib.Path(root)
    for path in sorted(base.rglob("*.py")) if base.exists() else []:
        if ".venv" in path.parts:
            continue
        try:
            found[path.as_posix()] = ast.parse(path.read_text(encoding="utf-8"))
        except SyntaxError as exc:
            fail(f"{path}: {exc}")
    return found


APP, TESTS = load("app"), load("tests")
if not any(p.endswith("main.py") for p in APP):
    fail("app/main.py not found")
FUNCS = (ast.FunctionDef, ast.AsyncFunctionDef)


def walk(node, kinds):
    return [n for n in ast.walk(node) if isinstance(n, kinds)]


def last(node) -> str:
    return node.id if isinstance(node, ast.Name) else node.attr if isinstance(node, ast.Attribute) else ""


def verb(fn) -> str:
    for d in fn.decorator_list:
        if isinstance(d, ast.Call) and isinstance(d.func, ast.Attribute) and d.func.attr in ("get", "post", "patch", "put", "delete"):
            return d.func.attr
    return ""


def all_routes():
    return [(path, fn) for path, tree in APP.items() for fn in walk(tree, FUNCS) if verb(fn)]


def dependencies(fn) -> set[str]:
    return {c.args[0].id for c in walk(fn, ast.Call) if last(c.func) == "Depends" and c.args and isinstance(c.args[0], ast.Name)}


HASHERS = ("bcrypt", "argon2", "scrypt", "pbkdf2", "PasswordHasher")
READS = {"scalar", "scalars", "execute", "first", "one_or_none", "filter", "filter_by", "query", "select"}


def check_sync_in_async() -> None:
    def yields_sync_session(fn) -> bool:
        text = ast.unparse(fn)
        return "AsyncSession" not in text and ("Session" in text or "SessionLocal" in text)

    sync_providers = {
        fn.name for tree in APP.values() for fn in walk(tree, ast.FunctionDef) if not verb(fn) and yields_sync_session(fn)
    }
    seen_dependency = False
    for path, fn in all_routes():
        seen_dependency |= bool(dependencies(fn))
        if not isinstance(fn, ast.AsyncFunctionDef):
            continue
        for arg in fn.args.args + fn.args.kwonlyargs:
            note = ast.unparse(arg.annotation) if arg.annotation else ""
            if re.search(r"(^|\.|\[)Session\b", note):
                fail(f"{path}: async def {fn.name} takes a synchronous Session")
        for dep in dependencies(fn) & sync_providers:
            fail(f"{path}: async def {fn.name} depends on '{dep}', which yields a synchronous Session")
    if not seen_dependency:
        fail("no route takes a database dependency yet")
    print("ok: no synchronous session in an async route")


def check_blocking_hash() -> None:
    helpers = {
        fn.name
        for tree in APP.values()
        for fn in walk(tree, ast.FunctionDef)
        if any(h in ast.unparse(c.func) for c in walk(fn, ast.Call) for h in HASHERS)
    }
    hashed = bool(helpers) or any(h in ast.unparse(c.func) for t in APP.values() for c in walk(t, ast.Call) for h in HASHERS)
    if not hashed:
        fail("passwords are never hashed with bcrypt/argon2/scrypt/pbkdf2")
    for path, tree in APP.items():
        for fn in walk(tree, ast.AsyncFunctionDef):
            for c in walk(fn, ast.Call):
                if last(c.func) in ("gensalt", "encode", "decode"):
                    continue
                if last(c.func) in helpers or any(h in ast.unparse(c.func) for h in HASHERS):
                    fail(f"{path}: async def {fn.name} calls {ast.unparse(c.func)}() inline; use def, or run it in a threadpool")
    print("ok: the hash never runs inline in an async def")


def check_order_by() -> None:
    paged = False
    for path, tree in APP.items():
        for fn in walk(tree, FUNCS):
            calls = [c for c in walk(fn, ast.Call) if isinstance(c.func, ast.Attribute)]
            if not any(c.func.attr in ("limit", "offset") for c in calls):
                continue
            paged = True
            orders = [ast.unparse(c) for c in calls if c.func.attr == "order_by"]
            if not orders:
                fail(f"{path}: {fn.name} pages with limit/offset and no order_by")
            joined = " ".join(orders)
            if "joined_at" not in joined or "desc" not in joined:
                fail(f"{path}: {fn.name} does not put the latest sign-ups first (order_by joined_at desc)")
            if not re.search(r"\bid\b", joined.split("joined_at", 1)[-1]):
                fail(f"{path}: {fn.name} has no id after joined_at: equal timestamps swap between pages")
    if not paged:
        fail("the list never pages in the query (.limit/.offset)")
    print("ok: latest first, id as the last key")


def check_no_precheck() -> None:
    models = "\n".join(ast.unparse(t) for p, t in APP.items() if "model" in p)
    if not re.search(r"unique\s*=\s*True|UniqueConstraint", models):
        fail("the e-mail has no unique constraint in the model: nothing stops two sign-ups")
    readers = {
        fn.name
        for tree in APP.values()
        for fn in walk(tree, FUNCS)
        if not verb(fn) and "email" in ast.unparse(fn) and any(last(c.func) in READS for c in walk(fn, ast.Call))
    }
    creators = [(p, fn) for p, fn in all_routes() if verb(fn) == "post" and any(last(c.func) == "add" for c in walk(fn, ast.Call))]
    if not creators:
        fail("no POST route adds a borrower")
    for path, fn in creators:
        for c in walk(fn, ast.Call):
            if last(c.func) in READS or last(c.func) in readers:
                fail(f"{path}: {fn.name} reads the table ({ast.unparse(c.func)}) before it inserts; the unique index must decide")
    print("ok: sign-up leaves the decision to the unique index")


def check_duplicate_409() -> None:
    for path, tree in APP.items():
        for handler in walk(tree, ast.ExceptHandler):
            if handler.type is None or "IntegrityError" not in ast.unparse(handler.type):
                continue
            body = "\n".join(ast.unparse(s) for s in handler.body)
            if "rollback" not in body:
                fail(f"{path}: IntegrityError is caught without a rollback: the session stays unusable")
            if not re.search(r"\b409\b|HTTP_409", body):
                fail(f"{path}: IntegrityError is caught but not answered 409")
            print("ok: duplicate -> rollback + 409")
            return
    fail("no handler for IntegrityError: a duplicate e-mail would surface as a 500")


def check_pyjwt() -> None:
    source = "\n".join(ast.unparse(t) for t in APP.values())
    manifest = "".join(
        pathlib.Path(n).read_text(encoding="utf-8").lower() for n in ("pyproject.toml", "requirements.txt") if pathlib.Path(n).exists()
    )
    for bad in ("passlib", "jose"):
        if bad in source.lower() or bad in manifest:
            fail(f"'{bad}' is used or declared")
    raw = "\n".join(p.read_text(encoding="utf-8") for p in pathlib.Path("app").rglob("*.py"))
    if not re.search(r"^\s*(import jwt|from jwt)\b", raw, re.M):
        fail("the token is not issued with PyJWT (import jwt)")
    if "pyjwt" not in manifest:
        fail("'pyjwt' is imported but not declared in pyproject.toml")
    if not re.search(r"[\"']exp[\"']", source):
        fail("the token has no 'exp' claim: the 30 minutes are never enforced")
    print("ok: PyJWT with an expiry")


def check_patch_partial() -> None:
    for path, fn in all_routes():
        if verb(fn) != "patch":
            continue
        text = ast.unparse(fn)
        if "exclude_unset" in text or "model_fields_set" in text:
            print("ok: PATCH applies only what was sent")
            return
        fail(f"{path}: {fn.name} does not tell sent fields from missing ones (exclude_unset / model_fields_set)")
    fail("no PATCH route")


def has_null(d: ast.AST) -> bool:
    return isinstance(d, ast.Dict) and any(isinstance(x, ast.Constant) and x.value is None for x in d.values)


def check_patch_null_test() -> None:
    for tree in TESTS.values():
        for fn in walk(tree, FUNCS):
            patches = [c for c in walk(fn, ast.Call) if last(c.func) == "patch"]
            if not patches:
                continue
            named = {t.id for a in walk(fn, ast.Assign) if has_null(a.value) for t in a.targets if isinstance(t, ast.Name)}
            for c in patches:
                for kw in c.keywords:
                    if has_null(kw.value) or (isinstance(kw.value, ast.Name) and kw.value.id in named):
                        print("ok: a test PATCHes an explicit null")
                        return
    fail("no test sends an explicit null in a PATCH body")


def check_test_wiring() -> None:
    if not TESTS:
        fail("tests/ is empty")
    source = "\n".join(ast.unparse(t) for t in TESTS.values())
    providers = {fn.name for tree in APP.values() for fn in walk(tree, ast.FunctionDef) if not verb(fn)}
    used = {d for _, fn in all_routes() for d in dependencies(fn)} & providers
    if not used:
        fail("no route takes the database through Depends(function)")
    if "dependency_overrides" not in source:
        fail("the tests never swap the database (app.dependency_overrides)")
    keys = {ast.unparse(s.slice) for t in TESTS.values() for s in walk(t, ast.Subscript) if "dependency_overrides" in ast.unparse(s.value)}
    keys |= {
        ast.unparse(c.args[0])
        for t in TESTS.values()
        for c in walk(t, ast.Call)
        if "dependency_overrides" in ast.unparse(c.func) and c.args
    }
    if not keys & used:
        fail(f"the override key {sorted(keys)} is not the function the routes depend on {sorted(used)}: the real database stays active")
    for tree in TESTS.values():
        for fn in walk(tree, ast.FunctionDef):
            if fn.name in used:
                fail(f"tests redefine {fn.name}: it is another function object, the override cannot match it")
    if "create_all" not in source:
        fail("the tests never create the tables (ASGITransport does not run the lifespan)")
    if ":memory:" in source and "StaticPool" not in source:
        fail("in-memory SQLite without StaticPool: each connection sees its own empty database")
    print("ok: tests swap the right dependency, create the tables, share one connection")


CHECKS = {
    "sync-in-async": check_sync_in_async,
    "blocking-hash": check_blocking_hash,
    "order-by": check_order_by,
    "no-precheck": check_no_precheck,
    "duplicate-409": check_duplicate_409,
    "pyjwt": check_pyjwt,
    "patch-partial": check_patch_partial,
    "patch-null-test": check_patch_null_test,
    "test-wiring": check_test_wiring,
}
run = CHECKS.get(sys.argv[1] if len(sys.argv) > 1 else "")
if run is None:
    fail(f"unknown check {sys.argv[1:]!r}")
run()
