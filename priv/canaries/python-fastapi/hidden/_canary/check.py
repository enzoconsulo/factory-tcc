"""Hidden criteria for the members API. Static checks (ast) over app/ and tests/: offline,
nothing is imported or run. Usage: python _canary/check.py <name>
"""

import ast
import pathlib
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


def check_override() -> None:
    used = set().union(*[depends_names(t) for _, t in APP]) if APP else set()
    if not used:
        fail("no route depends on a database dependency (Depends(get_db))")
    keys = []
    for f, t in TESTS:
        for sub in nodes(t, ast.Subscript):
            if name_of(sub.value) == "dependency_overrides":
                keys.append((f, t, sub.slice))
    if not keys:
        fail("the tests never replace the database dependency (app.dependency_overrides[get_db] = ...)")
    defined = {}  # name -> module that defines it
    for f, t in APP:
        for fn in nodes(t, (ast.FunctionDef, ast.AsyncFunctionDef)):
            defined.setdefault(fn.name, pathlib.PurePosixPath(f).stem)
    for f, t, key in keys:
        if isinstance(key, ast.Attribute):
            continue  # module.get_db: the object is looked up on the real module
        name = key.id if isinstance(key, ast.Name) else ""
        if name not in used:
            fail(f"{f}: overrides '{name}', which no route depends on")
        local_def = [fn for fn in nodes(t, (ast.FunctionDef, ast.AsyncFunctionDef)) if fn.name == name]
        if local_def:
            fail(f"{f}: '{name}' is redefined in the test file: the override will not match Depends({name})")
        imported = [i for i in nodes(t, ast.ImportFrom) if any(a.name == name for a in i.names)]
        if not imported:
            fail(f"{f}: '{name}' is not imported from the application")
        if module_tail(imported[0].module) != defined.get(name):
            fail(f"{f}: '{name}' is imported from '{imported[0].module}', not from the module that defines it ({defined.get(name)})")
    print("ok: the override targets the dependency the routes use")


def check_tables() -> None:
    for f, t in TESTS:
        for fn in nodes(t, (ast.FunctionDef, ast.AsyncFunctionDef)):
            if is_fixture(fn) and any(name_of(a) in ("create_all", "upgrade") for a in nodes(fn, ast.Attribute)):
                print("ok: tables are created in a fixture")
                return
    fail("no fixture creates the tables (Base.metadata.create_all): the lifespan does not run under ASGITransport")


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


def check_static_pool() -> None:
    memory = False
    pool = False
    engine = False
    for _, t in TESTS:
        for c in nodes(t, ast.Constant):
            if isinstance(c.value, str) and ":memory:" in c.value:
                memory = True
        pool = pool or any(name_of(n) == "StaticPool" for n in ast.walk(t))
        engine = engine or any(name_of(c.func) in ("create_engine", "create_async_engine") for c in nodes(t, ast.Call))
    if not engine:
        fail("the tests never create a test engine (in-memory SQLite requested)")
    if memory and not pool:
        fail("sqlite :memory: without poolclass=StaticPool: every connection sees its own empty database")
    print("ok: in-memory SQLite shares one connection")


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
            if not any(
                (isinstance(n, ast.Attribute) and n.attr == "id") or (isinstance(n, ast.Name) and n.id == "id")
                for c in order
                for n in ast.walk(c)
            ):
                fail(f"{f}: {fn.name} orders by a column that is not unique (add the id as the last sort key)")
    if not paged:
        fail("the list endpoint never paginates in the query (.limit/.offset)")
    print("ok: pagination orders by a unique column")


def check_patch_null() -> None:
    patches = [(f, fn) for f, fn, verb in routes() if verb == "patch"]
    if not patches:
        fail("no PATCH route")
    for f, fn in patches:
        src = ast.unparse(fn)
        dumped = any(
            name_of(c.func) == "model_dump"
            and any(k.arg == "exclude_unset" and isinstance(k.value, ast.Constant) and k.value.value is True for k in c.keywords)
            for c in nodes(fn, ast.Call)
        )
        if not dumped:
            fail(f"{f}: {fn.name} does not use model_dump(exclude_unset=True)")
        none_check = any(
            isinstance(cmp, ast.Compare) and any(isinstance(c, ast.Constant) and c.value is None for c in [cmp.left, *cmp.comparators])
            for cmp in nodes(fn, ast.Compare)
        )
        validators = any(
            name_of(n) in ("field_validator", "model_validator") for _, t in APP for n in ast.walk(t) if isinstance(n, (ast.Name, ast.Attribute))
        )
        if not none_check and not validators and "None" not in src.replace("exclude_unset", ""):
            fail(f"{f}: {fn.name} applies an explicit null straight to a NOT NULL column (exclude_unset does not guard it)")
        if not none_check and not validators:
            fail(f"{f}: {fn.name} never checks a sent null (is None) nor rejects it with a validator")
    print("ok: PATCH ignores unset fields and handles null")


def check_unique_column() -> None:
    for f, t in APP:
        for call in nodes(t, ast.Call):
            fname = name_of(call.func)
            if fname in ("Column", "mapped_column") and any(k.arg == "unique" and getattr(k.value, "value", None) is True for k in call.keywords):
                parent = [a for a in nodes(t, (ast.Assign, ast.AnnAssign)) if call in ast.walk(a)]
                if any("email" in ast.unparse(a).split("=")[0] for a in parent):
                    print("ok: e-mail column is unique")
                    return
            if fname == "UniqueConstraint" and any(isinstance(c, ast.Constant) and c.value == "email" for c in ast.walk(call)):
                print("ok: unique constraint on e-mail")
                return
            if fname == "Index" and any(k.arg == "unique" and getattr(k.value, "value", None) is True for k in call.keywords):
                if any(isinstance(c, ast.Constant) and c.value == "email" for c in ast.walk(call)) or "email" in ast.unparse(call):
                    print("ok: unique index on e-mail")
                    return
    fail("the e-mail has no unique column/constraint/index: only the database can stop a duplicate under concurrency")


def check_integrity() -> None:
    caught = False
    for f, t in APP:
        for handler in nodes(t, ast.ExceptHandler):
            if handler.type is not None and "IntegrityError" in ast.unparse(handler.type):
                caught = True
    if not caught:
        fail("IntegrityError is never caught: a duplicate e-mail becomes a 500 (or a pre-check SELECT races)")
    source = "\n".join(ast.unparse(t) for _, t in APP)
    if "409" not in source and "HTTP_409_CONFLICT" not in source:
        fail("a duplicate e-mail is not answered with 409")
    print("ok: IntegrityError becomes 409")


def check_hashing() -> None:
    source = "\n".join(ast.unparse(t) for _, t in APP)
    manifest = ""
    for name in ("pyproject.toml", "requirements.txt", "requirements-dev.txt"):
        if pathlib.Path(name).exists():
            manifest += pathlib.Path(name).read_text(encoding="utf-8").lower()
    for bad in ("passlib", "jose"):
        if bad in source.lower() or bad in manifest:
            fail(f"'{bad}' is used or declared: prefer bcrypt/argon2 directly (PyJWT for tokens)")
    uses = [lib for lib in ("bcrypt", "argon2", "scrypt", "pbkdf2_hmac") if lib in source]
    if not uses:
        fail("the password is never hashed (no bcrypt / argon2 / hashlib.scrypt)")
    for lib, package in (("bcrypt", "bcrypt"), ("argon2", "argon2-cffi")):
        if lib in uses and package not in manifest:
            fail(f"'{lib}' is imported but '{package}' is not declared in pyproject.toml")
    models = [t for f, t in APP if f.endswith("models.py")]
    for t in models:
        for assign in nodes(t, ast.AnnAssign):
            if isinstance(assign.target, ast.Name) and assign.target.id == "password":
                fail("a plain 'password' column in the model")
    print("ok: password hashing")


CHECKS = {
    "override": check_override,
    "tables": check_tables,
    "sync-in-async": check_sync_in_async,
    "static-pool": check_static_pool,
    "order-by": check_order_by,
    "patch-null": check_patch_null,
    "unique-column": check_unique_column,
    "integrity-409": check_integrity,
    "hashing": check_hashing,
}

run = CHECKS.get(sys.argv[1] if len(sys.argv) > 1 else "")
if run is None:
    fail(f"unknown check {sys.argv[1:]!r}")
run()
