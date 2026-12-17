# /// script
# requires-python = ">=3.10"
# dependencies = ["pywinpty>=3.1,<4; sys_platform == 'win32'", "pyte>=0.8,<0.9"]
# ///
"""The terminal driver of the simulated users (FAB-705.9): the browser driver's `replay`, for a
program that runs in a console. The factory copies it to <project>/_management/simulated_users/
and runs it from the project root:

    uv run --script _management/simulated_users/terminal.py replay <id>

It runs the reference path of the simulated task <id> of _management/simulated_users/tasks.json
in the real program, inside a pseudoconsole (no window, no keyboard taken), and rebuilds the
screen with `pyte`: exit 0 = the success text is on the screen, 1 = it is not (or the entry is
incomplete, or the program dies or draws nothing), 2 = it could not run (not Windows, no winpty).

An entry: {"id", "goal", "command": [argv...], "size": [cols, rows], "success": {"text"},
"reference": [{"kind": "press" | "type", "value"}]}. `{tmp}` in an argument becomes a new empty
directory, removed at the end. A success text already on the screen before the first key counts
only after it has left the screen at least once (R-U28). The screen judged is the one a console
would show: a full-screen program's alternate screen while it is on, and the main screen, as it
was, once the program leaves it (so a path that ends by quitting such a program ends on the main
screen).
"""

# shortcut: Windows only (the one host measured), add a stdlib pty branch when the factory runs on Unix
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

sys.stdout.reconfigure(encoding="utf-8")
sys.stderr.reconfigure(encoding="utf-8")
print("terminal-driver: started", file=sys.stderr, flush=True)

QUIET_S = 0.5  # the screen is ready after this long without output...
READY_LIMIT_S = 15  # ...or it never drew
STEP_S = 0.15  # between actions
SUCCESS_LIMIT_S = 5  # rereading the screen after the last action
REPLAY_LIMIT_S = int(os.environ.get("FACTORY_TERMINAL_LIMIT_MS", "60000")) / 1000  # env: tests only

E = "\x1b"
# The VT text a terminal sends for each key. `escape` goes in kitty's unambiguous form: a lone ESC
# glues to the next key and becomes alt+<key> (R-U21, item 4).
NAMED = {
    "up": E + "[A", "down": E + "[B", "right": E + "[C", "left": E + "[D",
    "enter": "\r", "escape": E + "[27u", "tab": "\t", "backspace": "\x7f", "delete": E + "[3~",
    "home": E + "[H", "end": E + "[F", "pageup": E + "[5~", "pagedown": E + "[6~", "space": " ",
    "f1": E + "OP", "f2": E + "OQ", "f3": E + "OR", "f4": E + "OS",
    **{f"f{n}": f"{E}[{code}~" for n, code in zip(range(5, 13), (15, 17, 18, 19, 20, 21, 23, 24))},
}
# pyte does not know kitty's keyboard sequences (CSI > 1 u, CSI < u) and draws their `u`.
KITTY = re.compile(r"\x1b\[[<>=?][\d;]*u")
# The alternate screen switch, which pyte 0.8 does not know.
# shortcut: a switch written with other modes (ESC[?1049;25h) is not seen, split the mode list when a program writes one
SWITCH = re.compile(r"\x1b\[\?(?:1049|1047|47)([hl])")


def text_of(step):
    """The text an action sends, or None if the action is not one the driver knows."""
    kind, value = step.get("kind"), step.get("value")
    if not isinstance(value, str) or value == "":
        return None
    if kind == "type":
        return value
    if kind != "press":
        return None
    if value in NAMED:
        return NAMED[value]
    ctrl = re.fullmatch(r"ctrl\+([a-z])", value)
    if ctrl:
        return chr(ord(ctrl[1]) - 96)
    return value if len(value) == 1 else None


def problems_of(task):
    command, success, reference = task.get("command"), task.get("success") or {}, task.get("reference")
    problems = [
        name
        for name, ok in [
            ("goal", isinstance(task.get("goal"), str) and task["goal"].strip()),
            ("command", isinstance(command, list) and command and all(isinstance(a, str) and a for a in command)),
            ("success.text", isinstance(success, dict) and isinstance(success.get("text"), str) and success["text"].strip()),
            ("reference", isinstance(reference, list) and reference),
        ]
        if not ok
    ]
    for i, step in enumerate(reference if isinstance(reference, list) else [], 1):
        if not isinstance(step, dict) or text_of(step) is None:
            problems.append(f"step {i} {json.dumps(step, ensure_ascii=False)} is not a known press or type")
    size = task.get("size", [80, 24])
    if not (isinstance(size, list) and len(size) == 2 and all(isinstance(n, int) and n > 0 for n in size)):
        problems.append("size as [columns, rows]")
    return problems


def records(text):
    """Each character in its own win32 input record, Vk=0 (R-U23 step 0b)."""
    # shortcut: keys reach programs in VT input mode only, send real key records when a record-reading program needs it
    units = text.encode("utf-16-le")
    codes = [int.from_bytes(units[i : i + 2], "little") for i in range(0, len(units), 2)]
    return "".join(f"{E}[0;0;{c};1;0;1_{E}[0;0;{c};0;0;1_" for c in codes)


def child_env(cols, rows):
    """The caller's environment, minus what `uv` put there for the driver, plus the size."""
    env = dict(os.environ)
    ours = os.path.normcase(os.path.abspath(sys.prefix))
    entries = env.get("PATH", "").split(os.pathsep)
    env["PATH"] = os.pathsep.join(p for p in entries if not os.path.normcase(os.path.abspath(p or ".")).startswith(ours))
    env.pop("VIRTUAL_ENV", None)
    env.update(COLUMNS=str(cols), LINES=str(rows))
    return env


def kill_tree(proc):
    if proc is not None and proc.isalive():
        subprocess.run(["taskkill", "/T", "/F", "/PID", str(proc.pid)], capture_output=True,
                       creationflags=subprocess.CREATE_NO_WINDOW)
    if proc is not None:
        try:
            proc.close(force=True)
        except OSError:
            pass


def run(task, PtyProcess, pyte):
    cols, rows = task.get("size", [80, 24])
    start = time.monotonic()
    deadline = start + REPLAY_LIMIT_S
    chunks, last = [], [start]

    def screen():
        # pyte draws both buffers on one grid: each switch starts a clean alternate screen or goes back to the main one.
        main = current = pyte.Screen(cols, rows)
        for i, part in enumerate(SWITCH.split(KITTY.sub("", "".join(chunks)))):
            if i % 2:
                current = pyte.Screen(cols, rows) if part == "h" else main
            else:
                pyte.Stream(current).feed(part)
        return [line.rstrip() for line in current.display]

    def shown():
        return "\n".join(line for line in screen() if line.strip())

    tmp = tempfile.mkdtemp(prefix="terminal-replay-")
    argv = [arg.replace("{tmp}", tmp) for arg in task["command"]]
    proc = None
    try:
        try:
            proc = PtyProcess.spawn(argv, cwd=os.getcwd(), env=child_env(cols, rows), dimensions=(rows, cols))
        except (OSError, RuntimeError) as error:
            print(f"{task['id']}: the program could not start: {error}", file=sys.stderr)
            return 1

        def drain():
            while True:
                try:
                    chunks.append(proc.read(8192))
                    last[0] = time.monotonic()
                except (EOFError, OSError):
                    return

        threading.Thread(target=drain, daemon=True).start()

        # Quiet screen: something drawn, then QUIET_S without output.
        ready_by = min(start + READY_LIMIT_S, deadline)
        while time.monotonic() < ready_by and not (time.monotonic() - last[0] >= QUIET_S and shown()):
            time.sleep(0.05)
        if not shown():
            print(f"{task['id']}: the program drew nothing in {ready_by - start:.1f} s", file=sys.stderr)
            return 1

        wanted = task["success"]["text"]

        def on_screen():
            return any(wanted in line for line in screen())

        # A text already on the ready screen proves nothing until it has been seen gone (R-U28).
        left = not on_screen()
        for i, step in enumerate(task["reference"], 1):
            if time.monotonic() >= deadline:
                print(f"{task['id']}: the replay passed its {REPLAY_LIMIT_S:.0f} s limit at step {i}", file=sys.stderr)
                return 1
            if not proc.isalive():
                print(f"{task['id']}: the program exited before step {i}; the screen:\n{shown()}", file=sys.stderr)
                return 1
            proc.write(records(text_of(step)))
            time.sleep(STEP_S)
            left = left or not on_screen()

        success_by = min(time.monotonic() + SUCCESS_LIMIT_S, deadline)
        while True:
            if not on_screen():
                left = True
            elif left:
                print(f"{task['id']}: the reference path reaches {json.dumps(wanted, ensure_ascii=False)}")
                return 0
            if time.monotonic() >= success_by:
                break
            time.sleep(0.2)
        if not left:
            print(f"{task['id']}: {json.dumps(wanted, ensure_ascii=False)} was already on the screen before the first key "
                  "and never left it: the replay proves nothing; choose a success text only the end of the path shows; "
                  f"the screen:\n{shown()}", file=sys.stderr)
            return 1
        exited = "" if proc.isalive() else (
            " (the program had exited: a full-screen program gives the console back as it was; "
            "end the reference path on the screen that shows the success)")
        print(f"{task['id']}: the reference path ends without {json.dumps(wanted, ensure_ascii=False)}{exited}; "
              f"the screen:\n{shown()}", file=sys.stderr)
        return 1
    finally:
        kill_tree(proc)
        shutil.rmtree(tmp, ignore_errors=True)


def replay(task_id):
    try:
        with open(os.path.join("_management", "simulated_users", "tasks.json"), encoding="utf-8") as handle:
            file = json.load(handle)
    except (OSError, ValueError):
        file = None
    tasks = file if isinstance(file, list) else (file or {}).get("tasks", []) if isinstance(file, dict) else []
    task = next((t for t in tasks if isinstance(t, dict) and t.get("id") == task_id), None)
    if task is None:
        print(f"simulated task {task_id} is not in _management/simulated_users/tasks.json", file=sys.stderr)
        return 1

    # The shape of the entry is proved before anything is launched, as in driver.mjs.
    problems = problems_of(task)
    if problems:
        print(f"simulated task {task_id} is incomplete: needs {', '.join(problems)}", file=sys.stderr)
        return 1

    if sys.platform != "win32":
        print("terminal driver: Windows only (no pseudoconsole driver for this system)", file=sys.stderr)
        return 2
    try:
        import pyte
        from winpty import PtyProcess
    except Exception as error:  # an import that fails for any reason is "could not run"
        print(f"terminal driver: winpty or pyte does not load: {error}", file=sys.stderr)
        return 2

    return run(task, PtyProcess, pyte)


if __name__ == "__main__":
    if len(sys.argv) == 3 and sys.argv[1] == "replay":
        sys.exit(replay(sys.argv[2]))
    print("usage: uv run --script terminal.py replay <task id>", file=sys.stderr)
    sys.exit(2)
