"""Console fixture of window_replay_test.exs (FAB-705.10), standard library only.

    python getwch_app.py <log>   reads key records with msvcrt.getwch() (what a pseudoconsole's
                                 Vk=0 records never give: arrows arrive as 0xE0 + a code), appends
                                 each key's name to <log> and prints `keys: <up><enter>Ação é`;
                                 ctrl+o opens a new console window running `getwch_app.py <log>.2`
                                 (a child of the window in front may take the front); ctrl+q quits
    python getwch_app.py gone    exit 0 if no process or console window named in pids.jsonl is
                                 left, else 1 naming them

At birth it appends {"pid", "hwnd" (its console window)} to pids.jsonl in the working directory.
"""

import ctypes
import json
import msvcrt
import os
import subprocess
import sys

k32, u32 = ctypes.windll.kernel32, ctypes.windll.user32
k32.GetConsoleWindow.restype = ctypes.c_void_p
k32.OpenProcess.restype = ctypes.c_void_p
k32.GetExitCodeProcess.argtypes = [ctypes.c_void_p, ctypes.POINTER(ctypes.c_ulong)]
u32.IsWindow.argtypes = [ctypes.c_void_p]

if sys.argv[1] == "gone":
    left = []
    with open("pids.jsonl", encoding="utf-8") as handle:
        for born in map(json.loads, handle):
            process, code = k32.OpenProcess(0x1000, False, born["pid"]), ctypes.c_ulong()  # QUERY_LIMITED_INFORMATION
            if process and k32.GetExitCodeProcess(process, ctypes.byref(code)) and code.value == 259:  # STILL_ACTIVE
                left.append(f"process {born['pid']}")
            if born["hwnd"] and u32.IsWindow(born["hwnd"]):
                left.append(f"console window {born['hwnd']}")
    print("left: " + ", ".join(left) if left else "none left")
    sys.exit(1 if left else 0)

log = sys.argv[1]
with open("pids.jsonl", "a", encoding="utf-8") as handle:
    handle.write(json.dumps({"pid": os.getpid(), "hwnd": k32.GetConsoleWindow()}) + "\n")
print("getwch ready", flush=True)
NAMES = {"\r": "enter", "\x1b": "escape", "\t": "tab", "\x08": "backspace", "\x0f": "ctrl+o", "\x11": "ctrl+q"}
EXTENDED = {"H": "up", "P": "down", "K": "left", "M": "right", "G": "home", "O": "end", "S": "delete"}
got = ""
while True:
    char = msvcrt.getwch()
    name = EXTENDED.get(msvcrt.getwch(), "extended?") if char in ("\x00", "\xe0") else NAMES.get(char, char)
    with open(log, "a", encoding="utf-8") as handle:
        handle.write(name + "\n")
    if name == "ctrl+q":
        sys.exit(0)
    if name == "ctrl+o":
        subprocess.Popen([sys.executable, __file__, log + ".2"], creationflags=subprocess.CREATE_NEW_CONSOLE)
    got += name if len(name) == 1 else f"<{name}>"
    print(f"keys: {got}", flush=True)
