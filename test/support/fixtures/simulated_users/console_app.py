"""Console fixture of terminal_replay_test.exs, standard library only.

    python console_app.py keys [<dir>]   draws, then redraws the keys it reads: `keys: <up>x<enter>...`
    python console_app.py hang           starts a child and waits without drawing anything
    python console_app.py once           draws, then exits at the first key it reads
    python console_app.py deaf           draws `fixture ready`, then never reads a key
    python console_app.py roundtrip      draws `home: no books yet`; ~0.5 s after the first key
                                         it draws `away`, and escape brings the home screen back
    python console_app.py fullscreen     draws `main: before the full screen`, enters the alternate
                                         screen with `fullscreen: waiting`, draws `fullscreen: done`
                                         at any key, and at `q` leaves the alternate screen and exits

It reads like a program in VT input mode (the form the driver sends, R-U23 step 0b): an
escape sequence arrives as characters, and a lone ESC glues to the next key (`<alt+x>`).
At birth it writes `born.txt` in the working directory; `keys` also writes `seen.json`
(its own `sys.executable` and what it found in <dir>), `hang` writes `hang.json` (the pids).
"""

import json
import msvcrt
import os
import subprocess
import sys
import time

mode, *rest = sys.argv[1:]
with open("born.txt", "w") as handle:
    handle.write(str(os.getpid()))

if mode == "hang":
    # Detached from the console: closing the pseudoconsole does not take it, only the tree kill does.
    child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(300)"], creationflags=subprocess.DETACHED_PROCESS)
    with open("hang.json", "w") as handle:
        json.dump([os.getpid(), child.pid], handle)
    time.sleep(300)
    sys.exit(0)

with open("seen.json", "w", encoding="utf-8") as handle:
    tmp = rest[0] if rest else None
    json.dump({"executable": sys.executable, "tmp": tmp, "tmp_entries": tmp and os.listdir(tmp)}, handle)

CSI = {"A": "up", "B": "down", "C": "right", "D": "left", "27u": "escape"}


def key():
    char = msvcrt.getwch()
    if char != "\x1b":
        return {"\r": "enter", "\t": "tab", "\x7f": "backspace"}.get(char, char)
    char = msvcrt.getwch()
    if char != "[":
        return "alt+" + char
    seq = ""
    while not "@" <= (char := msvcrt.getwch()) <= "~":
        seq += char
    return CSI.get(seq + char, "csi " + seq + char)


def draw(text):
    sys.stdout.write(text)
    sys.stdout.flush()


if mode == "deaf":
    draw("fixture ready")
    time.sleep(300)
    sys.exit(0)

if mode == "roundtrip":
    home = "\x1b[2J\x1b[1;1Hhome: no books yet"
    draw(home)
    slow = True
    while (name := key()) != "\x11":
        if slow:
            time.sleep(0.5)  # a loaded machine: the first key is read late
            slow = False
        draw(home if name == "escape" else "\x1b[2J\x1b[1;1Haway")
    sys.exit(0)

if mode == "fullscreen":
    # A full-screen program over a main screen that has text: `q` gives the main screen back and exits.
    draw("main: before the full screen")
    time.sleep(0.2)  # the pseudoconsole sends the main text before the switch
    draw("\x1b[?1049h\x1b[2J\x1b[1;1Hfullscreen: waiting")
    while key() != "q":
        draw("\x1b[1;1H\x1b[2Kfullscreen: done")
    draw("\x1b[?1049l")
    sys.exit(0)

if mode == "once":
    draw("fixture ready")
    key()
    sys.exit(0)

# The kitty keyboard push, as Textual writes it; the driver must not let it reach the screen.
draw("\x1b[?1049h\x1b[>1u\x1b[2J\x1b[1;1Hfixture ready\x1b[3;1Hctrl+q quits")
got = ""
while (name := key()) != "\x11":
    got += name if len(name) == 1 else f"<{name}>"
    # Redrawn in place: the pseudoconsole sends only what changed, so the line never travels whole.
    draw(f"\x1b[2;1H\x1b[2Kkeys: \x1b[<u{got}")
