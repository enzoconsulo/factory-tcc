# /// script
# requires-python = ">=3.10"
# ///
"""The real-window driver of the simulated users (FAB-705.10): it will drive a program's own
window with real keys and mouse (`SendInput`), which takes the keyboard and mouse of whoever is
at the computer. So it asks first, and the asking lives HERE, not in the caller:

    uv run --script window.py warn       the whole guard; granted, it watches and sends nothing
    uv run --script window.py selftest   the pure parts, no window and no input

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
import os
import subprocess
import sys
import time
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

    def abort(self):
        self.send([("key", vk, False) for vk in sorted(self.held)], releasing=True)
        say("aborted: the user moved")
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
        """events: ("key", vk, down) | ("move", dx, dy)."""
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


def as_input(event):
    kind, a, b = event
    if kind == "key":
        return INPUT(1, _EVENT(ki=KEYBDINPUT(a, 0, 0 if b else 0x0002, 0, 0)))  # KEYEVENTF_KEYUP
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


def warn():
    countdown = countdown_s(os.environ.get("FACTORY_WINDOW_COUNTDOWN_S"))
    hold = hold_s(os.environ.get("FACTORY_WINDOW_HOLD_S"))
    hours_ok = within_hours(os.environ.get("FACTORY_WINDOW_HOURS"), datetime.now(), countdown + hold)
    if sys.platform != "win32" or not hours_ok:
        line = refusal(sys.platform, hours_ok, 0, 0, "Default", 5)
    else:
        line = refusal(sys.platform, hours_ok, *where())
    if line:
        say(line)
        return 2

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
            return 2
        warning.set_count(int(left) + 1)
        if not checked and left < countdown - 0.5:
            say(f"foreground kept: {str(u32.GetForegroundWindow() == before).lower()}")
            checked = True
        time.sleep(0.05)

    instant = last_input()  # one reading decides and is the grant's instant: no move slips between
    decision = end_of_countdown((k32.GetTickCount() - instant) & 0xFFFFFFFF)
    say(decision)
    if decision != "granted":
        return 2
    guard = Guard(last_input)
    guard.grant(instant)
    warning.band("Factory pilot is using the keyboard: move the mouse to stop")
    guard.wait(hold, warning.pump)
    return 0


if __name__ == "__main__":
    if len(sys.argv) == 2 and sys.argv[1] in ("warn", "selftest"):
        sys.exit(warn() if sys.argv[1] == "warn" else selftest())
    print("usage: uv run --script window.py warn | selftest", file=sys.stderr)
    sys.exit(2)
