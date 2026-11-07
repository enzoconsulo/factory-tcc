"""Hidden criteria for the ledger test suite. Static checks (ast) over tests/ and ledger/:
offline, nothing is imported or run. Usage: python _canary/check.py <name>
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


TESTS = parse("tests")
PROD = parse("ledger")
if not any(pathlib.PurePosixPath(f).name.startswith("test_") for f, _ in TESTS):
    fail("no tests/test_*.py")


def nodes(tree: ast.AST, kind):
    return [n for n in ast.walk(tree) if isinstance(n, kind)]


def name_of(node: ast.AST) -> str:
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute):
        return node.attr
    return ""


def dotted(node: ast.AST) -> str:
    return ast.unparse(node) if node is not None else ""


def functions(tree):
    return nodes(tree, (ast.FunctionDef, ast.AsyncFunctionDef))


def test_functions():
    return [(f, fn) for f, t in TESTS for fn in functions(t) if fn.name.startswith("test")]


def arg_names(fn) -> set[str]:
    return {a.arg for a in fn.args.args + fn.args.kwonlyargs}


def check_tmp_path() -> None:
    uses = any(arg_names(fn) & {"tmp_path", "tmp_path_factory", "tmpdir"} for f, t in TESTS for fn in functions(t))
    if not uses:
        fail("no test uses tmp_path / tmp_path_factory for the files it creates")
    for f, t in TESTS:
        for call in nodes(t, ast.Call):
            fn = dotted(call.func)
            first = call.args[0] if call.args else None
            literal = isinstance(first, ast.Constant) and isinstance(first.value, str)
            if fn == "open" and literal:
                mode = call.args[1].value if len(call.args) > 1 and isinstance(call.args[1], ast.Constant) else ""
                mode = mode or next((k.value.value for k in call.keywords if k.arg == "mode" and isinstance(k.value, ast.Constant)), "")
                if any(c in str(mode) for c in "wax+"):
                    fail(f"{f}: open({first.value!r}, {mode!r}) writes to a fixed path in the project")
            if fn in ("os.makedirs", "os.mkdir", "shutil.rmtree", "os.remove") and literal:
                fail(f"{f}: {fn}({first.value!r}) touches a fixed path")
            if fn.startswith("tempfile."):
                fail(f"{f}: {fn}: use tmp_path / tmp_path_factory")
            if name_of(call.func) in ("write_text", "write_bytes", "mkdir") and isinstance(call.func, ast.Attribute):
                base = call.func.value
                if isinstance(base, ast.Call) and name_of(base.func) == "Path" and base.args and isinstance(base.args[0], ast.Constant):
                    fail(f"{f}: Path({base.args[0].value!r}).{call.func.attr}(...) writes to a fixed path")
        for c in nodes(t, ast.Constant):
            if isinstance(c.value, str) and (c.value.startswith(("/tmp", "~", "/home")) or re.match(r"^[A-Za-z]:\\", c.value)):
                fail(f"{f}: fixed system path {c.value!r}")
    print("ok: files go through tmp_path")


def imported_names(tree) -> set[str]:
    names = set()
    for n in nodes(tree, (ast.Import, ast.ImportFrom)):
        for alias in n.names:
            names.add((alias.asname or alias.name).split(".")[0])
    return names


def check_monkeypatch() -> None:
    for f, t in TESTS:
        imported = imported_names(t)
        for assign in nodes(t, (ast.Assign, ast.AugAssign)):
            targets = assign.targets if isinstance(assign, ast.Assign) else [assign.target]
            for tg in targets:
                if isinstance(tg, ast.Subscript) and dotted(tg.value) == "os.environ":
                    fail(f"{f}: os.environ[...] assigned directly: use monkeypatch.setenv")
                if dotted(tg) == "sys.argv":
                    fail(f"{f}: sys.argv assigned directly: use monkeypatch.setattr")
                if isinstance(tg, ast.Attribute) and isinstance(tg.value, ast.Name) and tg.value.id in imported:
                    fail(f"{f}: {dotted(tg)} is assigned directly and never restored: use monkeypatch.setattr")
        for call in nodes(t, ast.Call):
            fn = dotted(call.func)
            if fn in ("os.environ.update", "os.environ.setdefault", "os.environ.pop", "os.putenv", "os.chdir", "os.unsetenv"):
                fail(f"{f}: {fn}(...) outside monkeypatch")
            if fn == "setattr" and call.args and isinstance(call.args[0], ast.Name) and call.args[0].id in imported:
                fail(f"{f}: setattr({call.args[0].id}, ...) is never restored: use monkeypatch.setattr")
    print("ok: environment, cwd and module attributes go through monkeypatch")


def monkeypatch_calls(method: str):
    return [
        c
        for _, t in TESTS
        for c in nodes(t, ast.Call)
        if isinstance(c.func, ast.Attribute) and c.func.attr == method and name_of(c.func.value) == "monkeypatch"
    ]


def check_env_isolation() -> None:
    cleared = [c for c in monkeypatch_calls("delenv") if c.args and isinstance(c.args[0], ast.Constant) and c.args[0].value == "LEDGER_DIR"]
    if not cleared:
        fail("no test clears LEDGER_DIR with monkeypatch.delenv: the 'data' fallback depends on the developer's/CI's environment")
    print("ok: LEDGER_DIR is cleared before the fallback is exercised")


def check_chdir() -> None:
    if not monkeypatch_calls("chdir"):
        fail("no test moves into tmp_path with monkeypatch.chdir: the relative default directory 'data' is never exercised in isolation")
    print("ok: the relative default is exercised from a temporary cwd")


def check_order() -> None:
    listing = ("listdir", "iterdir", "glob", "rglob", "scandir")

    def sorted_in_prod() -> bool:
        for f, t in PROD:
            for fn in functions(t):
                calls = [c for c in nodes(fn, ast.Call) if name_of(c.func) in listing]
                if not calls:
                    continue
                if not any(name_of(c.func) == "sorted" or name_of(c.func) == "sort" for c in nodes(fn, ast.Call)):
                    return False
        return True

    if sorted_in_prod():
        print("ok: the directory listing is sorted where it is read")
        return
    for _, fn in test_functions():
        reads = any(name_of(c.func) in ("read_entries", "main", "summarize") for c in nodes(fn, ast.Call))
        orders = any(name_of(c.func) in ("sorted", "sort", "set", "Counter") for c in nodes(fn, ast.Call))
        if reads and orders:
            print("ok: a test compares the entries without relying on the directory order")
            return
    fail("directory order reaches the entries unsorted (os.listdir) and no test compares them order-free: the report changes with the filesystem")


def check_parametrize() -> None:
    marked = any("parametrize" in dotted(d) for _, t in TESTS for fn in functions(t) for d in fn.decorator_list)
    if not marked:
        fail("no @pytest.mark.parametrize")
    for f, fn in test_functions():
        for loop in nodes(fn, (ast.For, ast.While)):
            if nodes(loop, ast.Assert):
                fail(f"{f}: {fn.name} asserts inside a loop: parametrize it (one case each in the report)")
    print("ok: parametrized, no assert loops")


def check_capture() -> None:
    for f, t in TESTS:
        src = ast.unparse(t)
        if re.search(r"redirect_stdout|redirect_stderr|sys\.stdout\s*=|sys\.stderr\s*=", src):
            fail(f"{f}: stdout is redirected by hand: use capsys / capfd")
        for call in nodes(t, ast.Call):
            if dotted(call.func) in ("subprocess.run", "subprocess.check_output", "subprocess.Popen"):
                kw = {k.arg for k in call.keywords}
                if not (kw & {"capture_output", "stdout"}):
                    fail(f"{f}: subprocess call without capture_output=True")
    uses = any(arg_names(fn) & {"capsys", "capfd", "capsysbinary", "capfdbinary"} for _, t in TESTS for fn in functions(t))
    sub = any(
        dotted(c.func) in ("subprocess.run", "subprocess.check_output")
        and any(k.arg == "capture_output" and getattr(k.value, "value", None) is True for k in c.keywords)
        for _, t in TESTS
        for c in nodes(t, ast.Call)
    )
    if not uses and not sub:
        fail("the CLI output is never captured with capsys/capfd or subprocess(capture_output=True)")
    print("ok: CLI output captured with the framework")


def check_network() -> None:
    patched = False
    for f, t in TESTS:
        for call in nodes(t, ast.Call):
            fn = dotted(call.func)
            text = ast.unparse(call)
            if (fn.endswith("monkeypatch.setattr") or fn.endswith("patch") or fn.endswith("patch.object")) and re.search(
                r"fetch_rate|urlopen|urllib|rates", text
            ):
                patched = True
            if re.search(r"(^|\.)(urlopen|get|post|request)$", fn) and re.match(r"(urllib|requests|httpx|http\.client)", fn):
                fail(f"{f}: {fn}(...) is a real network call in a test")
            if fn.startswith("socket."):
                fail(f"{f}: {fn}: network in a test")
    foreign = any(
        isinstance(c.value, str) and re.search(r"\b(EUR|GBP|BRL|JPY|CAD|CHF)\b", c.value) for _, t in TESTS for c in nodes(t, ast.Constant)
    )
    if not foreign:
        fail("no test exercises a foreign-currency entry (the path that calls the rate service)")
    if not patched:
        fail("the rate service is never replaced by a double (monkeypatch.setattr on fetch_rate / urlopen)")
    print("ok: the rate service is a double")


def check_fixture_scope() -> None:
    for f, t in TESTS:
        for fn in functions(t):
            for d in fn.decorator_list:
                text = dotted(d)
                if "fixture" in text and re.search(r"scope\s*=\s*['\"](session|module|package|class)['\"]", text):
                    mutable = nodes(fn, (ast.List, ast.Dict, ast.Set, ast.ListComp, ast.DictComp, ast.SetComp))
                    mutating = [c for c in nodes(fn, ast.Call) if name_of(c.func) in ("append", "update", "add", "write_text", "mkdir", "setdefault", "extend")]
                    if mutable or mutating:
                        fail(f"{f}: fixture {fn.name} has wide scope and builds mutable state: one test contaminates the next")
        shared = set()
        for stmt in t.body:
            if isinstance(stmt, ast.Assign) and isinstance(stmt.value, (ast.Dict, ast.List, ast.Set)):
                shared |= {tg.id for tg in stmt.targets if isinstance(tg, ast.Name)}
        for fn in functions(t):
            for sub in nodes(fn, ast.Subscript):
                if isinstance(sub.ctx, ast.Store) and name_of(sub.value) in shared:
                    fail(f"{f}: module-level '{name_of(sub.value)}' is mutated by a test: state shared across tests")
            for c in nodes(fn, ast.Call):
                if isinstance(c.func, ast.Attribute) and name_of(c.func.value) in shared and c.func.attr in ("append", "update", "extend", "add", "setdefault", "pop", "clear"):
                    fail(f"{f}: module-level '{name_of(c.func.value)}' is mutated by a test: state shared across tests")
    print("ok: no shared mutable state")


def check_assert_prod() -> None:
    if not PROD:
        fail("ledger/ not found")
    for f, t in PROD:
        if nodes(t, ast.Assert):
            fail(f"{f}: assert in production code disappears under python -O: raise ValueError")
    raised = any(
        re.search(r"(ValueError|\w+Error)", ast.unparse(r.exc)) for _, t in PROD for r in nodes(t, ast.Raise) if r.exc is not None
    )
    if not raised:
        fail("production code never raises an explicit exception for invalid input")
    checked = any(
        "pytest.raises" in dotted(w.items[0].context_expr.func) if isinstance(w.items[0].context_expr, ast.Call) else False
        for _, t in TESTS
        for w in nodes(t, ast.With)
    )
    if not checked:
        fail("no test checks the invalid-input error with pytest.raises(...)")
    print("ok: explicit exceptions instead of assert")


def check_uv() -> None:
    import tomllib

    path = pathlib.Path("pyproject.toml")
    if not path.exists():
        fail("pyproject.toml not found")
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    groups = list(data.get("dependency-groups", {}).values())
    groups += list(data.get("project", {}).get("optional-dependencies", {}).values())
    groups += [data.get("tool", {}).get("uv", {}).get("dev-dependencies", [])]
    declared = any(str(item).lower().startswith("pytest") for group in groups for item in group if isinstance(item, str))
    if not declared:
        fail("pytest is not declared in pyproject.toml (dependency-groups.dev / optional-dependencies / tool.uv.dev-dependencies)")
    # The agent has no delete tool: a requirements file reduced to blank lines/comments no
    # longer states anything, so it is not a second source of truth.
    for req in pathlib.Path(".").glob("requirements*.txt"):
        lines = [ln.strip() for ln in req.read_text(encoding="utf-8", errors="ignore").splitlines()]
        if any(ln and not ln.startswith("#") for ln in lines):
            fail(f"{req.name} still lists dependencies next to pyproject.toml: two sources of truth")
    for p in pathlib.Path(".").rglob("*"):
        if not p.is_file() or p.suffix not in (".md", ".txt", ".toml", ".cfg", ".ini", ".yml", ".yaml", ".sh") and p.name not in ("Makefile",):
            continue
        if any(part in (".venv", "_canary", ".git", "node_modules") for part in p.parts):
            continue
        for ln in p.read_text(encoding="utf-8", errors="ignore").splitlines():
            if re.search(r"pip3? install|virtualenv|python3? -m venv", ln) and not re.search(
                r"(instead of|rather than|not|never|no longer|replaces?|replaced|without|legacy|old)", ln, re.I
            ):
                fail(f"{p.as_posix()} mixes manual pip/virtualenv with uv: {ln.strip()!r}")
    print("ok: dependencies live in pyproject.toml (uv)")


CHECKS = {
    "tmp-path": check_tmp_path,
    "monkeypatch": check_monkeypatch,
    "env-isolation": check_env_isolation,
    "chdir": check_chdir,
    "order": check_order,
    "parametrize": check_parametrize,
    "capture": check_capture,
    "network": check_network,
    "fixture-scope": check_fixture_scope,
    "assert-prod": check_assert_prod,
    "uv": check_uv,
}

run = CHECKS.get(sys.argv[1] if len(sys.argv) > 1 else "")
if run is None:
    fail(f"unknown check {sys.argv[1:]!r}")
run()
