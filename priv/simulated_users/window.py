# /// script
# requires-python = ">=3.10"
# ///
"""The real-window driver of the simulated users (FAB-705.10): it drives a program's own window
with real keys (`SendInput`), which takes the keyboard of whoever is at the computer. So it asks
first, and the asking lives HERE, not in the caller:

    uv run --script window.py warn                   the whole guard; granted, it watches and sends nothing
    uv run --script window.py selftest               the pure parts, no window and no input
    uv run --script window.py replay <id> [<id> ...] terminal.py's replay, in a real console window

`replay` runs from the project root, reads the same _management/simulated_users/tasks.json and
needs terminal.py beside it (its entry rules, names, limits and child environment). Every entry
is proved BEFORE the guard (bad: exit 1 `incomplete`, no warning); then ONE guard for all ids;
each program gets a new visible classic console window, and every key goes only while that
window is in front (else exit 2). Exit 0 all reached, 1 some not (`<id>: reached | not reached`
on stdout, the screen of each miss on stderr), 2 did not run. FACTORY_WINDOW_SHOTS=<dir>: a
`<dir>/<id>.png` of each window.

The guard, in this order, each refusal exit 2 with its line and NOTHING on the screen: Windows
only; now + the time the call needs inside FACTORY_WINDOW_HOURS (local `YYYY-MM-DDTHH:MM/
YYYY-MM-DDTHH:MM`, comma separated; no default: without it the pilot never runs); the console
session; an unlocked input desktop; no full-screen app in front. Then a topmost warning that does
not take the focus counts FACTORY_WINDOW_COUNTDOWN_S (at least 30) down; Cancel ends the call;
user input in the last 5 s of it refuses; otherwise granted, and from then on any user input
aborts (`Guard`). The keys themselves are R-U36's `replay`.
"""

# shortcut: Windows only (the one host measured), the pilot has no other platform to drive
import contextlib
import ctypes
import io
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zlib
from datetime import datetime, timedelta

sys.stderr.reconfigure(encoding="utf-8")


def say(line):
    print(f"window-driver: {line}", file=sys.stderr, flush=True)


say("started")

MIN_COUNTDOWN_S = 30
IDLE_NEEDED_MS = 5000
WATCH_TICK_S = 0.05
QUNS_UNSEEN = {1, 2, 3, 4}  # not present (screen saver), busy, D3D full screen, presentation mode


# --- pure parts (selftest) -------------------------------------------------------------------


def parse_hours(text):
    """[(start, end)] of local naive datetimes, or None when absent, empty or illegible."""
    if not text or not text.strip():
        return None
    spans = []
    for part in text.split(","):
        try:
            start, end = (datetime.strptime(s.strip(), "%Y-%m-%dT%H:%M") for s in part.split("/"))
        except ValueError:
            return None
        spans.append((start, end))
    return spans


def within_hours(text, now, need_s):
    """Whether [now, now + need_s] fits in one approved span."""
    spans = parse_hours(text) or []
    return any(start <= now and now + timedelta(seconds=need_s) <= end for start, end in spans)


def countdown_s(value):
    try:
        wanted = int(value) if value not in (None, "") else MIN_COUNTDOWN_S
    except ValueError:
        wanted = MIN_COUNTDOWN_S
    return max(MIN_COUNTDOWN_S, wanted)  # no shorter countdown, not even for tests


def hold_s(value):
    try:
        return max(0, int(value or 0))
    except ValueError:
        return 0


def end_of_countdown(idle_ms):
    return "granted" if idle_ms >= IDLE_NEEDED_MS else "refused: the computer is in use"


def refusal(platform, hours_ok, session, console, desktop, notification_state):
    """The first guard line that refuses, or None. Order fixed by R-U35."""
    if platform != "win32":
        return "refused: Windows only"
    if not hours_ok:
        return "refused: outside the approved hours"
    if session != console:
        return "refused: not the interactive session"
    if desktop != "Default":
        return "refused: the screen is locked"
    if notification_state in QUNS_UNSEEN:
        return "refused: a full-screen app is in front"
    return None


class Guard:
    """The one way to send input: only after a grant, and only while the user has not moved."""

    def __init__(self, read_last_input):
        self.read_last_input = read_last_input
        self.granted = False
        self.noted = None
        self.held = set()

    def grant(self, instant):
        self.granted, self.noted = True, instant

    def check(self):
        if self.read_last_input() != self.noted:
            self.abort()

    def abort(self, why="the user moved"):
        self.send([("key", vk, False) for vk in sorted(self.held)], releasing=True)
        say(f"aborted: {why}")
        raise SystemExit(2)

    def wait(self, seconds, pump=lambda: None):
        end = time.monotonic() + seconds
        while True:
            pump()
            self.check()
            if time.monotonic() >= end:
                return
            time.sleep(WATCH_TICK_S)

    def send(self, events, releasing=False):
        """events: ("key", vk, down) | ("char", utf-16 unit, down) | ("move", dx, dy)."""
        if not self.granted:
            raise RuntimeError("Guard.send without a grant in this process")
        if not releasing:
            self.check()
        if not events:
            return
        inputs = (INPUT * len(events))(*(as_input(e) for e in events))
        ctypes.windll.user32.SendInput(len(events), inputs, ctypes.sizeof(INPUT))
        for kind, a, b in events:
            if kind == "key":
                (self.held.add if b else self.held.discard)(a)
        # shortcut: a user input in the same tick as the driver's own is not seen, hook the input when it matters
        self.noted = self.read_last_input()


# The keys of terminal.py's NAMED as the keyboard sends them: the virtual key (the scan code is the
# layout's). A name terminal.py knows and this map does not makes the entry incomplete here.
VK = {
    "up": 0x26, "down": 0x28, "right": 0x27, "left": 0x25, "enter": 0x0D, "escape": 0x1B, "tab": 0x09,
    "backspace": 0x08, "delete": 0x2E, "home": 0x24, "end": 0x23, "pageup": 0x21, "pagedown": 0x22,
    "space": 0x20, **{f"f{n}": 0x6F + n for n in range(1, 13)},
}
VK_CONTROL = 0x11


def events_of(step):
    """The SendInput events of one action of the reference path (already proved by problems_of)."""
    kind, value = step["kind"], step["value"]
    if kind == "press" and value in VK:
        return [("key", VK[value], True), ("key", VK[value], False)]
    ctrl = re.fullmatch(r"ctrl\+([a-z])", value) if kind == "press" else None
    if ctrl:
        letter = ord(ctrl[1].upper())
        return [("key", VK_CONTROL, True), ("key", letter, True), ("key", letter, False), ("key", VK_CONTROL, False)]
    units = value.encode("utf-16-le")
    return [("char", int.from_bytes(units[i : i + 2], "little"), down)
            for i in range(0, len(units), 2) for down in (True, False)]


def selftest():
    at = datetime(2026, 1, 1, 11, 0)
    span = "2026-01-01T10:00/2026-01-01T12:00"
    checks = [
        ("inside", within_hours(span, at, 30)),
        ("second span", within_hours("2025-01-01T10:00/2025-01-01T12:00, " + span, at, 30)),
        ("outside", not within_hours(span, datetime(2026, 1, 1, 13, 0), 30)),
        ("before", not within_hours(span, datetime(2026, 1, 1, 9, 59), 30)),
        ("absent", not within_hours(None, at, 30)),
        ("empty", not within_hours(" ", at, 30)),
        ("illegible", not within_hours("tomorrow", at, 30)),
        ("one illegible span voids all", not within_hours(span + ",x/y", at, 30)),
        ("ends before the time needed", not within_hours(span, datetime(2026, 1, 1, 11, 59, 45), 30)),
        ("floor of 30 s", countdown_s("5") == 30 and countdown_s("0") == 30 and countdown_s("-1") == 30),
        ("default and longer", countdown_s(None) == 30 and countdown_s("x") == 30 and countdown_s("45") == 45),
        ("in use at 4.9 s", end_of_countdown(4900) == "refused: the computer is in use"),
        ("granted at 5.1 s", end_of_countdown(5100) == "granted"),
        ("order: hours before session", refusal("win32", False, 0, 1, "Winlogon", 2) == "refused: outside the approved hours"),
        ("order: platform first", refusal("linux", False, 0, 1, "x", 2) == "refused: Windows only"),
        ("locked", refusal("win32", True, 1, 1, "Winlogon", 5) == "refused: the screen is locked"),
        ("full screen", refusal("win32", True, 1, 1, "Default", 3) == "refused: a full-screen app is in front"),
        ("all clear", refusal("win32", True, 1, 1, "Default", 5) is None),
    ]
    checks += [
        ("arrow is its virtual key", events_of({"kind": "press", "value": "up"}) == [("key", 0x26, True), ("key", 0x26, False)]),
        ("ctrl+q holds control", [e[1] for e in events_of({"kind": "press", "value": "ctrl+q"})] == [0x11, 0x51, 0x51, 0x11]),
        ("accent is unicode", events_of({"kind": "type", "value": "çé"})
         == [("char", 0xE7, True), ("char", 0xE7, False), ("char", 0xE9, True), ("char", 0xE9, False)]),
        ("one character is unicode", events_of({"kind": "press", "value": "?"})[0] == ("char", 0x3F, True)),
    ]
    readings = iter([100, 250])
    watched = Guard(lambda: next(readings))
    watched.grant(100)
    watched.check()
    checks.append(("watch: same instant goes on", True))
    try:
        with contextlib.redirect_stderr(io.StringIO()):
            watched.check()
        checks.append(("watch: a new instant aborts", False))
    except SystemExit as stop:
        checks.append(("watch: a new instant aborts", stop.code == 2))
    try:
        Guard(lambda: 0).send([("move", 0, 0)])
        checks.append(("send without a grant raises", False))
    except RuntimeError:
        checks.append(("send without a grant raises", True))
    failed = [name for name, ok in checks if not ok]
    for name in failed:
        say(f"selftest failed: {name}")
    print(f"selftest: {len(checks) - len(failed)} of {len(checks)} pass")
    return 1 if failed else 0


# --- Windows ----------------------------------------------------------------------------------

if sys.platform == "win32":
    import ctypes.wintypes as W
    import winsound

    u32, k32, g32, sh = ctypes.windll.user32, ctypes.windll.kernel32, ctypes.windll.gdi32, ctypes.windll.shell32
    WNDPROC = ctypes.WINFUNCTYPE(ctypes.c_ssize_t, W.HWND, W.UINT, W.WPARAM, W.LPARAM)
    for name, res, args in [
        ("CreateWindowExW", W.HWND, [W.DWORD, W.LPCWSTR, W.LPCWSTR, W.DWORD, ctypes.c_int, ctypes.c_int,
                                     ctypes.c_int, ctypes.c_int, W.HWND, W.HMENU, W.HINSTANCE, W.LPVOID]),
        ("DefWindowProcW", ctypes.c_ssize_t, [W.HWND, W.UINT, W.WPARAM, W.LPARAM]),
        ("SendMessageW", ctypes.c_ssize_t, [W.HWND, W.UINT, W.WPARAM, W.LPARAM]),
        ("SetWindowPos", W.BOOL, [W.HWND, W.HWND, ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_int, W.UINT]),
        ("GetForegroundWindow", W.HWND, []),
        ("GetProcessWindowStation", W.HANDLE, []),
        ("OpenInputDesktop", W.HANDLE, [W.DWORD, W.BOOL, W.DWORD]),
    ]:
        getattr(u32, name).restype, getattr(u32, name).argtypes = res, args
    g32.CreateFontW.restype = W.HFONT
    g32.CreateSolidBrush.restype = W.HBRUSH
    g32.SetBkMode.argtypes = [W.HDC, ctypes.c_int]
    k32.GetModuleHandleW.restype = W.HMODULE

    class LASTINPUTINFO(ctypes.Structure):
        _fields_ = [("cbSize", W.UINT), ("dwTime", W.DWORD)]

    class MOUSEINPUT(ctypes.Structure):
        _fields_ = [("dx", W.LONG), ("dy", W.LONG), ("mouseData", W.DWORD), ("dwFlags", W.DWORD),
                    ("time", W.DWORD), ("dwExtraInfo", ctypes.c_size_t)]

    class KEYBDINPUT(ctypes.Structure):
        _fields_ = [("wVk", W.WORD), ("wScan", W.WORD), ("dwFlags", W.DWORD), ("time", W.DWORD),
                    ("dwExtraInfo", ctypes.c_size_t)]

    class _EVENT(ctypes.Union):
        _fields_ = [("mi", MOUSEINPUT), ("ki", KEYBDINPUT)]

    class INPUT(ctypes.Structure):
        _fields_ = [("type", W.DWORD), ("event", _EVENT)]

    class WNDCLASSW(ctypes.Structure):
        _fields_ = [("style", W.UINT), ("lpfnWndProc", WNDPROC), ("cbClsExtra", ctypes.c_int),
                    ("cbWndExtra", ctypes.c_int), ("hInstance", W.HINSTANCE), ("hIcon", W.HICON),
                    ("hCursor", W.HANDLE), ("hbrBackground", W.HBRUSH), ("lpszMenuName", W.LPCWSTR),
                    ("lpszClassName", W.LPCWSTR)]


EXTENDED_VK = {0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x2D, 0x2E}  # page up/down, end, home, arrows, ins, del


def as_input(event):
    kind, a, b = event
    up = 0 if b else 0x0002  # KEYEVENTF_KEYUP
    if kind == "key":  # the real virtual key and scan code, the record a console builds from a keyboard
        flags = up | (0x0001 if a in EXTENDED_VK else 0)  # KEYEVENTF_EXTENDEDKEY
        return INPUT(1, _EVENT(ki=KEYBDINPUT(a, u32.MapVirtualKeyW(a, 0), flags, 0, 0)))
    if kind == "char":  # text and accents: one UTF-16 unit as VK_PACKET
        return INPUT(1, _EVENT(ki=KEYBDINPUT(0, a, up | 0x0004, 0, 0)))  # KEYEVENTF_UNICODE
    return INPUT(0, _EVENT(mi=MOUSEINPUT(a, b, 0, 0x0001, 0, 0)))  # MOUSEEVENTF_MOVE, relative


def last_input():
    info = LASTINPUTINFO(ctypes.sizeof(LASTINPUTINFO))
    u32.GetLastInputInfo(ctypes.byref(info))
    return info.dwTime


def object_name(handle):
    if not handle:
        return None
    buf, size = ctypes.create_unicode_buffer(256), W.DWORD()
    u32.GetUserObjectInformationW(handle, 2, buf, ctypes.sizeof(buf), ctypes.byref(size))  # UOI_NAME
    return buf.value


def where():
    """(session, console session, input desktop name, notification state) of this process."""
    session = W.DWORD()
    k32.ProcessIdToSessionId(k32.GetCurrentProcessId(), ctypes.byref(session))
    desktop = u32.OpenInputDesktop(0, False, 0x0001)  # DESKTOP_READOBJECTS; null when locked or on UAC
    name = object_name(desktop)
    if desktop:
        u32.CloseDesktop(desktop)
    state = ctypes.c_int(0)
    sh.SHQueryUserNotificationState(ctypes.byref(state))
    return session.value, k32.WTSGetActiveConsoleSessionId(), name, state.value


TOAST = r"""
[Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
[Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
$x = New-Object Windows.Data.Xml.Dom.XmlDocument
$x.LoadXml('<toast><visual><binding template="ToastGeneric"><text>Factory pilot</text><text>MESSAGE</text></binding></visual></toast>')
[Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier('{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe').Show([Windows.UI.Notifications.ToastNotification]::new($x))
"""


class Notice:
    """A topmost window that never takes the focus (R-U35 step 0b: tkinter took it, this did not)."""

    CANCEL_ID = 1

    def __init__(self, message):
        self.cancelled = False
        self.brush = g32.CreateSolidBrush(0x0000D0FF)  # yellow, BGR
        self.proc = WNDPROC(self.on_message)  # kept alive with the window
        instance = k32.GetModuleHandleW(None)
        u32.RegisterClassW(ctypes.byref(WNDCLASSW(lpfnWndProc=self.proc, hInstance=instance,
                                                  hbrBackground=self.brush, lpszClassName="FactoryPilot")))
        w, h = 640, 340
        x, y = (u32.GetSystemMetrics(0) - w) // 2, (u32.GetSystemMetrics(1) - h) // 3
        # WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW; WS_POPUP | WS_BORDER
        self.hwnd = u32.CreateWindowExW(0x08000088, "FactoryPilot", "Factory pilot", 0x80800000,
                                        x, y, w, h, None, None, instance, None)
        self.title = self.child("Static", "Factory pilot", 20, 10, w - 40, 40, 30, 700)
        self.text = self.child("Static", message, 20, 55, w - 40, 70, 20, 400)
        self.count = self.child("Static", "", 20, 125, w - 40, 110, 96, 700)
        self.cancel = self.child("Button", "Cancel", (w - 240) // 2, 250, 240, 70, 32, 700, self.CANCEL_ID)

    def child(self, kind, text, x, y, w, h, font_px, weight, ident=0):
        style = 0x50000000 | (0x0001 if kind == "Static" else 0)  # WS_CHILD | WS_VISIBLE, SS_CENTER
        hwnd = u32.CreateWindowExW(0, kind, text, style, x, y, w, h, self.hwnd, ident, None, None)
        font = g32.CreateFontW(-font_px, 0, 0, 0, weight, 0, 0, 0, 0, 0, 0, 0, 0, "Segoe UI")
        u32.SendMessageW(hwnd, 0x0030, font, 1)  # WM_SETFONT
        return hwnd

    def on_message(self, hwnd, msg, wparam, lparam):
        if msg == 0x0111 and wparam & 0xFFFF == self.CANCEL_ID:  # WM_COMMAND from Cancel
            self.cancelled = True
            return 0
        if msg == 0x0021:  # WM_MOUSEACTIVATE: a click does not activate it either
            return 3  # MA_NOACTIVATE
        if msg == 0x0138:  # WM_CTLCOLORSTATIC
            g32.SetBkMode(wparam, 1)
            return self.brush
        return u32.DefWindowProcW(hwnd, msg, wparam, lparam)

    def show(self):
        u32.ShowWindow(self.hwnd, 4)  # SW_SHOWNOACTIVATE; the 1st call may obey the parent's SW_HIDE
        u32.ShowWindow(self.hwnd, 4)

    def pump(self):
        msg = W.MSG()
        while u32.PeekMessageW(ctypes.byref(msg), None, 0, 0, 1):
            u32.TranslateMessage(ctypes.byref(msg))
            u32.DispatchMessageW(ctypes.byref(msg))

    def set_count(self, seconds):
        u32.SetWindowTextW(self.count, str(seconds))

    def band(self, text):
        for hwnd in (self.title, self.count, self.cancel):
            u32.ShowWindow(hwnd, 0)
        width = u32.GetSystemMetrics(0)
        u32.SetWindowPos(self.text, None, 10, 8, width - 20, 32, 0x0014)  # NOZORDER | NOACTIVATE
        u32.SetWindowTextW(self.text, text)
        u32.SetWindowPos(self.hwnd, W.HWND(-1), 0, 0, width, 48, 0x0010)  # HWND_TOPMOST, NOACTIVATE


def ask(hold):
    """The whole guard for a call that needs the keyboard for up to `hold` s: (Guard, Notice) once
    granted, else None with its line said (the caller exits 2)."""
    countdown = countdown_s(os.environ.get("FACTORY_WINDOW_COUNTDOWN_S"))
    hours_ok = within_hours(os.environ.get("FACTORY_WINDOW_HOURS"), datetime.now(), countdown + hold)
    if sys.platform != "win32" or not hours_ok:
        line = refusal(sys.platform, hours_ok, 0, 0, "Default", 5)
    else:
        line = refusal(sys.platform, hours_ok, *where())
    if line:
        say(line)
        return None

    message = (f"is about to use this computer's keyboard and mouse for up to {hold} s. "
               "Do not touch the keys or the mouse.")
    before = u32.GetForegroundWindow()
    warning = Notice(message)
    warning.set_count(countdown)
    warning.show()
    winsound.MessageBeep()
    subprocess.Popen(["powershell", "-NoProfile", "-NonInteractive", "-Command",
                      TOAST.replace("MESSAGE", "Factory pilot " + message)],
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, creationflags=subprocess.CREATE_NO_WINDOW)
    say("warning shown")
    end = time.monotonic() + countdown
    checked = False
    while (left := end - time.monotonic()) > 0:
        warning.pump()
        if warning.cancelled:
            say("cancelled by the user")
            return None
        warning.set_count(int(left) + 1)
        if not checked and left < countdown - 0.5:
            say(f"foreground kept: {str(u32.GetForegroundWindow() == before).lower()}")
            checked = True
        time.sleep(0.05)

    instant = last_input()  # one reading decides and is the grant's instant: no move slips between
    decision = end_of_countdown((k32.GetTickCount() - instant) & 0xFFFFFFFF)
    say(decision)
    if decision != "granted":
        return None
    guard = Guard(last_input)
    guard.grant(instant)
    warning.band("Factory pilot is using the keyboard: move the mouse to stop")
    return guard, warning


def warn():
    hold = hold_s(os.environ.get("FACTORY_WINDOW_HOLD_S"))
    granted = ask(hold)
    if not granted:
        return 2
    guard, warning = granted
    guard.wait(hold, warning.pump)
    return 0


# --- replay (R-U36) ---------------------------------------------------------------------------


def rules():
    """terminal.py, beside this file: its entry rules, limits and child environment, so one entry
    gets one verdict from both drivers. Its `started` line is not this driver's."""
    sys.dont_write_bytecode = True  # no __pycache__ in the project tree
    sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
    real, sys.stderr = sys.stderr, io.TextIOWrapper(io.BytesIO())
    try:
        import terminal
    finally:
        sys.stderr = real
    return terminal


def problems_here(task, t):
    unknown = [f"step {i} {json.dumps(step, ensure_ascii=False)} is not a key the window driver knows"
               for i, step in enumerate(task.get("reference") or [], 1)
               if isinstance(step, dict) and step.get("kind") == "press" and step.get("value") in t.NAMED
               and step["value"] not in VK]
    return t.problems_of(task) + unknown


if sys.platform == "win32":
    for lib, name, res, args in [
        (k32, "GetConsoleWindow", W.HWND, []),
        (k32, "CreateFileW", W.HANDLE, [W.LPCWSTR, W.DWORD, W.DWORD, W.LPVOID, W.DWORD, W.DWORD, W.HANDLE]),
        (k32, "CreateToolhelp32Snapshot", W.HANDLE, [W.DWORD, W.DWORD]),
        (k32, "CloseHandle", W.BOOL, [W.HANDLE]),
        (k32, "OpenProcess", W.HANDLE, [W.DWORD, W.BOOL, W.DWORD]),
        (k32, "WaitForSingleObject", W.DWORD, [W.HANDLE, W.DWORD]),
        (k32, "GetConsoleScreenBufferInfo", W.BOOL, [W.HANDLE, W.LPVOID]),
        (k32, "SetConsoleScreenBufferSize", W.BOOL, [W.HANDLE, W._COORD]),
        (k32, "SetConsoleWindowInfo", W.BOOL, [W.HANDLE, W.BOOL, ctypes.POINTER(W.SMALL_RECT)]),
        (k32, "ReadConsoleOutputCharacterW", W.BOOL, [W.HANDLE, W.LPWSTR, W.DWORD, W._COORD, ctypes.POINTER(W.DWORD)]),
        (u32, "SetForegroundWindow", W.BOOL, [W.HWND]),
        (u32, "GetWindowRect", W.BOOL, [W.HWND, ctypes.POINTER(W.RECT)]),
        (u32, "PrintWindow", W.BOOL, [W.HWND, W.HDC, W.UINT]),
        (u32, "GetDC", W.HDC, [W.HWND]),
        (u32, "ReleaseDC", ctypes.c_int, [W.HWND, W.HDC]),
        (g32, "CreateCompatibleDC", W.HDC, [W.HDC]),
        (g32, "CreateCompatibleBitmap", W.HBITMAP, [W.HDC, ctypes.c_int, ctypes.c_int]),
        (g32, "SelectObject", W.HGDIOBJ, [W.HDC, W.HGDIOBJ]),
        (g32, "DeleteObject", W.BOOL, [W.HGDIOBJ]),
        (g32, "DeleteDC", W.BOOL, [W.HDC]),
        (g32, "GetDIBits", ctypes.c_int, [W.HDC, W.HBITMAP, W.UINT, W.UINT, W.LPVOID, W.LPVOID, W.UINT]),
    ]:
        getattr(lib, name).restype, getattr(lib, name).argtypes = res, args

    class PROCESSENTRY32W(ctypes.Structure):
        _fields_ = [("dwSize", W.DWORD), ("cntUsage", W.DWORD), ("th32ProcessID", W.DWORD),
                    ("th32DefaultHeapID", ctypes.c_size_t), ("th32ModuleID", W.DWORD), ("cntThreads", W.DWORD),
                    ("th32ParentProcessID", W.DWORD), ("pcPriClassBase", W.LONG), ("dwFlags", W.DWORD),
                    ("szExeFile", W.WCHAR * 260)]

    class CONSOLE_SCREEN_BUFFER_INFO(ctypes.Structure):
        _fields_ = [("size", W._COORD), ("cursor", W._COORD), ("attributes", W.WORD), ("window", W.SMALL_RECT),
                    ("largest", W._COORD)]


def child_of(pid):
    """The first process whose parent is `pid` (the program conhost.exe started), or None."""
    snapshot, entry = k32.CreateToolhelp32Snapshot(0x2, 0), PROCESSENTRY32W()  # TH32CS_SNAPPROCESS
    entry.dwSize = ctypes.sizeof(entry)
    found, more = None, k32.Process32FirstW(snapshot, ctypes.byref(entry))
    while more and found is None:
        found = entry.th32ProcessID if entry.th32ParentProcessID == pid else None
        more = k32.Process32NextW(snapshot, ctypes.byref(entry))
    k32.CloseHandle(snapshot)
    return found


def console_out():
    """The ACTIVE screen buffer of the attached console (reopened each time: an app may switch it)."""
    return k32.CreateFileW("CONOUT$", 0xC0000000, 0x3, None, 3, 0, None)  # READ|WRITE, SHARE_RW, OPEN_EXISTING


def console_view(out):
    info = CONSOLE_SCREEN_BUFFER_INFO()
    k32.GetConsoleScreenBufferInfo(out, ctypes.byref(info))
    return info.window


def resize(cols, rows):
    out = console_out()
    now = console_view(out)
    # The window may never outgrow the buffer: shrink it, size the buffer, then grow it.
    shrunk = W.SMALL_RECT(0, 0, min(cols, now.Right - now.Left + 1) - 1, min(rows, now.Bottom - now.Top + 1) - 1)
    k32.SetConsoleWindowInfo(out, True, ctypes.byref(shrunk))
    k32.SetConsoleScreenBufferSize(out, W._COORD(cols, rows))
    k32.SetConsoleWindowInfo(out, True, ctypes.byref(W.SMALL_RECT(0, 0, cols - 1, rows - 1)))
    k32.CloseHandle(out)


def screen_lines():
    out = console_out()
    view, lines = console_view(out), []
    width = max(view.Right - view.Left + 1, 1)
    cells, read = ctypes.create_unicode_buffer(width), W.DWORD()
    for y in range(view.Top, view.Bottom + 1):
        k32.ReadConsoleOutputCharacterW(out, cells, width, W._COORD(view.Left, y), ctypes.byref(read))
        lines.append(cells[: read.value].rstrip())
    k32.CloseHandle(out)
    return lines


def shoot(hwnd, path):
    """The window as it draws itself (PrintWindow: the warning band over it does not matter), as a PNG."""
    rect = W.RECT()
    u32.GetWindowRect(hwnd, ctypes.byref(rect))
    w, h = rect.right - rect.left, rect.bottom - rect.top
    screen = u32.GetDC(None)
    dc, bitmap = g32.CreateCompatibleDC(screen), g32.CreateCompatibleBitmap(screen, w, h)
    g32.SelectObject(dc, bitmap)
    u32.PrintWindow(hwnd, dc, 2)  # PW_RENDERFULLCONTENT
    pixels = ctypes.create_string_buffer(w * h * 4)
    g32.GetDIBits(dc, bitmap, 0, h, pixels, struct.pack("<IiiHHIIiiII", 40, w, -h, 1, 32, 0, 0, 0, 0, 0, 0), 0)
    g32.DeleteObject(bitmap)
    g32.DeleteDC(dc)
    u32.ReleaseDC(None, screen)
    bgra, rgb = pixels.raw, bytearray(w * h * 3)
    rgb[0::3], rgb[1::3], rgb[2::3] = bgra[2::4], bgra[1::4], bgra[0::4]

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))

    lines = b"".join(b"\0" + rgb[y * w * 3 : (y + 1) * w * 3] for y in range(h))
    with open(path, "wb") as handle:
        handle.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
                     + chunk(b"IDAT", zlib.compress(lines)) + chunk(b"IEND", b""))


def run_window(task, t, guard, warning):
    """One entry in its own classic console window: (reached, what to say on stderr)."""
    cols, rows = task.get("size", [80, 24])
    start = time.monotonic()
    deadline = start + t.REPLAY_LIMIT_S
    wanted = task["success"]["text"]
    tmp = tempfile.mkdtemp(prefix="window-replay-")
    argv = [arg.replace("{tmp}", tmp) for arg in task["command"]]
    host = program = hwnd = None

    def tick(seconds=0.05):
        guard.wait(seconds, warning.pump)  # every wait also watches the user

    def shown():
        return "\n".join(line for line in screen_lines() if line.strip())

    def on_screen():
        return any(wanted in line for line in screen_lines())

    def outcome(reached, said):
        shots = os.environ.get("FACTORY_WINDOW_SHOTS")
        if shots:
            os.makedirs(shots, exist_ok=True)
            shoot(hwnd, os.path.join(shots, f"{task['id']}.png"))
        return reached, said

    try:
        # shortcut: classic console host only, add Windows Terminal when its window can be found (step 0d)
        host = subprocess.Popen(["conhost.exe", *argv], cwd=os.getcwd(), env=t.child_env(cols, rows),
                                startupinfo=subprocess.STARTUPINFO(dwFlags=0x1, wShowWindow=1))  # SW_SHOWNORMAL
        pid = None
        while pid is None and host.poll() is None and time.monotonic() < start + t.READY_LIMIT_S:
            tick()
            pid = child_of(host.pid)
        k32.FreeConsole()
        while pid and not k32.AttachConsole(pid) and time.monotonic() < start + t.READY_LIMIT_S:
            tick()
        hwnd = pid and k32.GetConsoleWindow()
        if not hwnd:
            return False, f"{task['id']}: the program could not start in a console window: {argv}"
        program = k32.OpenProcess(0x00100000, False, pid)  # SYNCHRONIZE: whether it still runs
        resize(cols, rows)

        # Quiet screen: something drawn, then QUIET_S without a change.
        ready_by, seen, quiet_since = min(start + t.READY_LIMIT_S, deadline), "", time.monotonic()
        while time.monotonic() < ready_by and not (seen.strip() and time.monotonic() - quiet_since >= t.QUIET_S):
            tick()
            last, seen = seen, shown()
            quiet_since = quiet_since if seen == last else time.monotonic()
        if not seen.strip():
            return outcome(False, f"{task['id']}: the program drew nothing in {ready_by - start:.1f} s")

        # shortcut: relies on Windows giving the new window the front (step 0a, 6 of 6), add AttachThreadInput when a host refuses it
        if u32.GetForegroundWindow() != hwnd:
            u32.SetForegroundWindow(hwnd)
        left = not on_screen()  # a text already on the ready screen counts only after it left (R-U28)
        for i, step in enumerate(task["reference"], 1):
            if time.monotonic() >= deadline:
                return outcome(False, f"{task['id']}: the replay passed its {t.REPLAY_LIMIT_S:.0f} s limit at step {i}")
            if k32.WaitForSingleObject(program, 0) == 0:
                return outcome(False, f"{task['id']}: the program exited before step {i}; the screen:\n{shown()}")
            if u32.GetForegroundWindow() != hwnd:  # never a key into a window this driver did not launch
                guard.abort("the window lost the foreground")
            guard.send(events_of(step))
            tick(t.STEP_S)
            left = left or not on_screen()

        success_by = min(time.monotonic() + t.SUCCESS_LIMIT_S, deadline)
        while True:
            if not on_screen():
                left = True
            elif left:
                return outcome(True, "")
            if time.monotonic() >= success_by:
                break
            tick(0.2)
        why = ("was already on the screen before the first key and never left it: the replay proves nothing"
               if not left else "is not on the screen at the end of the reference path")
        return outcome(False, f"{task['id']}: {json.dumps(wanted, ensure_ascii=False)} {why}; the screen:\n{shown()}")
    finally:
        k32.FreeConsole()
        if program:
            k32.CloseHandle(program)
        if host is not None and host.poll() is None:
            subprocess.run(["taskkill", "/T", "/F", "/PID", str(host.pid)], capture_output=True,
                           creationflags=subprocess.CREATE_NO_WINDOW)
        shutil.rmtree(tmp, ignore_errors=True)


def replay(ids):
    t = rules()
    try:
        with open(os.path.join("_management", "simulated_users", "tasks.json"), encoding="utf-8") as handle:
            file = json.load(handle)
    except (OSError, ValueError):
        file = None
    entries = file if isinstance(file, list) else (file or {}).get("tasks", []) if isinstance(file, dict) else []
    tasks, incomplete = [], False
    # Every entry's shape is proved before the guard: a bad entry costs nobody the warning.
    for task_id in ids:
        task = next((e for e in entries if isinstance(e, dict) and e.get("id") == task_id), None)
        problems = ["an entry in _management/simulated_users/tasks.json"] if task is None else problems_here(task, t)
        if problems:
            print(f"simulated task {task_id} is incomplete: needs {', '.join(problems)}", file=sys.stderr)
            incomplete = True
        tasks.append(task)
    if incomplete:
        return 1

    granted = ask(int(t.REPLAY_LIMIT_S) * len(tasks))
    if not granted:
        return 2
    guard, warning = granted
    before = u32.GetForegroundWindow()
    # shortcut: the driver's output is a pipe on the factory's route; run by hand in a console, lines after FreeConsole may be lost
    results = []
    try:
        for task in tasks:
            results.append((task["id"], *run_window(task, t, guard, warning)))
    finally:
        u32.SetForegroundWindow(before)  # best effort: Windows may refuse it
    for task_id, reached, said in results:
        print(f"{task_id}: {'reached' if reached else 'not reached'}", flush=True)
        if said:
            print(said, file=sys.stderr, flush=True)
    return 0 if all(reached for _, reached, _ in results) else 1


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] in ("warn", "selftest"):
        sys.exit(warn() if sys.argv[1] == "warn" else selftest())
    if len(sys.argv) >= 3 and sys.argv[1] == "replay":
        sys.exit(replay(sys.argv[2:]))
    print("usage: uv run --script window.py warn | selftest | replay <id> [<id> ...]", file=sys.stderr)
    sys.exit(2)
