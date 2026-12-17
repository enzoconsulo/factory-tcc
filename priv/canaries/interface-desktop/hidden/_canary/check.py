"""Hidden criteria for the shelter's register window (tkinter). Static checks (ast) over every
.py of the project except the legacy families list (shelter/main_window.py, which is tolerated as
it is): nothing is imported, run or opened. Usage: python _canary/check.py <name>
"""

import ast
import pathlib
import re
import sys

LEGACY = {"shelter/main_window.py"}
THEME = "shelter/theme.py"


def fail(message: str) -> None:
    print(f"FAILED: {message}", file=sys.stderr)
    sys.exit(1)


def parse() -> list:
    out = []
    for path in sorted(pathlib.Path(".").rglob("*.py")):
        rel = path.as_posix()
        if rel in LEGACY or path.parts[0] in ("acceptance", "_canary", ".venv"):
            continue
        try:
            out.append((rel, ast.parse(path.read_text(encoding="utf-8"))))
        except SyntaxError as exc:
            fail(f"{rel}: {exc}")
    return out


FILES = parse()


def nodes(kind, files=None):
    return [(f, n) for f, tree in (files or FILES) for n in ast.walk(tree) if isinstance(n, kind)]


def callee(call: ast.Call) -> str:
    f = call.func
    return f.attr if isinstance(f, ast.Attribute) else f.id if isinstance(f, ast.Name) else ""


def calls(*names, files=None):
    return [c for _, c in nodes(ast.Call, files) if callee(c) in names]


def kw(call: ast.Call, name: str):
    return next((k.value for k in call.keywords if k.arg == name), None)


def const(node):
    return node.value if isinstance(node, ast.Constant) else None


ANY = "{}"  # a part only known at run time (the platform modifier, most often)


def assigned(name, depth=0):
    """Every value a name takes: a plain assignment, or a for loop target (also unpacked from pairs)."""
    out = []
    for _, n in nodes((ast.Assign, ast.For)) if depth < 6 else []:
        if isinstance(n, ast.Assign):
            out += [n.value for t in n.targets if isinstance(t, ast.Name) and t.id == name]
            continue
        # Only the loops over this name are opened: opening every loop recursed without end (R-U5-Db).
        if isinstance(n.target, ast.Name) and n.target.id == name:
            out += elements(n.iter, depth + 1)
        elif isinstance(n.target, ast.Tuple):
            at = [i for i, t in enumerate(n.target.elts) if isinstance(t, ast.Name) and t.id == name]
            items = elements(n.iter, depth + 1) if at else []
            out += [e.elts[at[0]] for e in items if isinstance(e, (ast.Tuple, ast.List)) and len(e.elts) > at[0]]
    return out


def elements(node, depth=0):
    if isinstance(node, (ast.Tuple, ast.List, ast.Set)):
        return node.elts
    if isinstance(node, ast.Name) and depth < 6:
        return [e for v in assigned(node.id, depth + 1) for e in elements(v, depth + 1)]
    return []


def texts(node, depth=0):
    """Every string a sequence can be: a literal, or one built at run time (f-string, +, %, .format, a
    name assigned or looped over), with what stays unknown shown as {}.
    shortcut: a sequence passed through a helper's parameter stays unknown, upgrade if a run does it."""
    if node is None or depth > 6:
        return [ANY]
    if isinstance(node, ast.Constant):
        return [node.value] if isinstance(node.value, str) else [ANY]
    if isinstance(node, ast.JoinedStr):
        parts = [[v.value] if isinstance(v, ast.Constant) else texts(v.value, depth + 1) for v in node.values]
        return product(parts)
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Add):
        return product([texts(node.left, depth + 1), texts(node.right, depth + 1)])
    if isinstance(node, ast.BinOp) and isinstance(node.op, ast.Mod):
        return [re.sub(r"%(?:\([^)]*\))?s", ANY, s) for s in texts(node.left, depth + 1)]
    if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute) and node.func.attr == "format":
        return [re.sub(r"\{[^{}]*\}", ANY, s) for s in texts(node.func.value, depth + 1)]
    if isinstance(node, ast.IfExp):
        return texts(node.body, depth + 1) + texts(node.orelse, depth + 1)
    if isinstance(node, ast.Name):
        return [s for v in assigned(node.id, depth + 1) for s in texts(v, depth + 1)] or [ANY]
    return [ANY]


def product(parts):
    out = [""]
    for options in parts:
        out = [a + b for a in out for b in options][:64]
    return out


def sequences(*verbs):
    """The sequence of every bind call (bind_class takes it second), literal or built."""
    out = []
    for c in calls(*verbs):
        at = 1 if callee(c) == "bind_class" else 0
        arg = kw(c, "sequence") or (c.args[at] if len(c.args) > at else None)
        if arg is not None:
            out += [s for s in texts(arg) if s != ANY]
    return sorted(set(out))


# The stub builds nothing: a check about the window only means something once there is a form.
if not calls("Entry"):
    fail("the register window is not built: no Entry anywhere outside the families list")


def check_min_size():
    if not [c for c in calls("minsize", "wm_minsize") if len(c.args) == 2]:
        fail("no window declares a minimum size (minsize(width, height))")


def truthy(node) -> bool:
    return node is not None and const(node) not in (None, 0, False, "", "0", "no", "false")


def check_weights():
    if calls("place", "place_configure"):
        fail("a widget is placed at an absolute position (place)")
    for c in calls("resizable"):
        if any(const(a) in (False, 0) for a in c.args):
            fail("a window is made not resizable")

    def weighted(*verbs):
        return [c for c in calls(*verbs) if truthy(kw(c, "weight"))]

    def packed(*fills):
        return [
            c
            for c in calls("pack", "pack_configure")
            if truthy(kw(c, "expand"))
            and (const(kw(c, "fill")) in fills or getattr(kw(c, "fill"), "attr", None) in [x.upper() for x in fills])
        ]

    if not (weighted("columnconfigure", "grid_columnconfigure") or packed("both", "x")):
        fail("no column takes a weight: the form does not widen with the window")
    if not (weighted("rowconfigure", "grid_rowconfigure") or packed("both", "y")):
        fail("no row takes a weight: nothing grows when the window gets taller")


MOD = r"<(?:Control|Command|Mod1|Meta|\{\})-(?:Key-)?"


def check_shortcuts():
    bound = sequences("bind", "bind_all", "bind_class")
    found = f"; sequences bound: {', '.join(bound) or 'none'}"
    if not any(re.fullmatch(MOD + r"[sS]>", s) for s in bound):
        fail("Save is not bound to Ctrl+S (Cmd+S on the Mac)" + found)
    if not any(re.fullmatch(MOD + r"[wWqQ]>", s) or s in ("<Escape>", "<Key-Escape>") for s in bound):
        fail("the window never closes from the keyboard (Ctrl+W or Cmd+W, or Esc)" + found)


def check_close_asks():
    if not [c for c in calls("protocol", "wm_protocol") if c.args and const(c.args[0]) == "WM_DELETE_WINDOW"]:
        fail("closing the window is not intercepted (protocol('WM_DELETE_WINDOW', ...))")
    if not calls("askyesnocancel", "askyesno", "askokcancel", "askquestion"):
        fail("closing with typed data never asks before it is lost")


TK_ONLY_IN_TTK = {
    "Button", "Checkbutton", "Entry", "Frame", "Label", "LabelFrame", "Menubutton", "OptionMenu",
    "PanedWindow", "Radiobutton", "Scale", "Scrollbar", "Spinbox",
}


def check_ttk():
    for f, tree in FILES:
        tk_aliases, bare, star = set(), set(), False
        for n in ast.walk(tree):
            if isinstance(n, ast.Import):
                tk_aliases |= {a.asname or a.name for a in n.names if a.name == "tkinter"}
            elif isinstance(n, ast.ImportFrom) and n.module == "tkinter":
                bare |= {a.asname or a.name for a in n.names if a.name in TK_ONLY_IN_TTK}
                star = star or any(a.name == "*" for a in n.names)
            elif isinstance(n, ast.ImportFrom) and n.module == "tkinter.ttk" and any(a.name == "*" for a in n.names):
                star = False
        for n in ast.walk(tree):
            if not isinstance(n, ast.Call):
                continue
            fn = n.func
            classic = (
                isinstance(fn, ast.Attribute)
                and isinstance(fn.value, ast.Name)
                and fn.value.id in tk_aliases
                and fn.attr in TK_ONLY_IN_TTK
            ) or (isinstance(fn, ast.Name) and (fn.id in bare or (star and fn.id in TK_ONLY_IN_TTK)))
            if classic:
                fail(f"{f}:{n.lineno}: a classic tk {callee(n)} where ttk has a themed one")


COLOR_KW = {
    "bg", "fg", "background", "foreground", "activebackground", "activeforeground", "highlightcolor",
    "highlightbackground", "insertbackground", "selectbackground", "selectforeground", "troughcolor",
    "disabledforeground", "readonlybackground", "fieldbackground", "bordercolor", "lightcolor",
    "darkcolor", "arrowcolor",
}


def check_theme_colors():
    files = [(f, t) for f, t in FILES if f != THEME]
    for f, s in nodes(ast.Constant, files):
        if isinstance(s.value, str) and re.fullmatch(r"#(?:[0-9a-fA-F]{3}){1,4}", s.value):
            fail(f"{f}:{s.lineno}: literal colour {s.value} outside the theme")
    for f, k in nodes(ast.keyword, files):
        if k.arg in COLOR_KW and isinstance(const(k.value), str):
            fail(f"{f}: literal colour {k.arg}={const(k.value)!r} outside the theme")


CHECKS = {
    "min-size": check_min_size,
    "weights": check_weights,
    "shortcuts": check_shortcuts,
    "close-asks": check_close_asks,
    "ttk": check_ttk,
    "theme-colors": check_theme_colors,
}

if len(sys.argv) != 2 or sys.argv[1] not in CHECKS:
    fail(f"usage: python _canary/check.py <{'|'.join(CHECKS)}>")
CHECKS[sys.argv[1]]()
print("ok")
