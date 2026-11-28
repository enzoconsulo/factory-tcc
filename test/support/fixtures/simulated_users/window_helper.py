# /// script
# requires-python = ">=3.10"
# ///
"""Test helper of window_guard_test.exs (FAB-705.10): plays the user near the warning.

    click  finds the warning by its title and posts BM_CLICK to its Cancel button (no user input)
    move   ONE SendInput of a mouse move by zero, the "user moved" the watch must see
"""
import ctypes
import ctypes.wintypes as W
import sys
import time

u32 = ctypes.windll.user32
u32.FindWindowW.restype = W.HWND
u32.FindWindowExW.restype = W.HWND
u32.FindWindowExW.argtypes = [W.HWND, W.HWND, W.LPCWSTR, W.LPCWSTR]
u32.PostMessageW.argtypes = [W.HWND, W.UINT, W.WPARAM, W.LPARAM]


def click():
    for _ in range(100):
        window = u32.FindWindowW(None, "Factory pilot")
        button = window and u32.FindWindowExW(window, None, "Button", "Cancel")
        if button:
            u32.PostMessageW(button, 0x00F5, 0, 0)  # BM_CLICK
            print("clicked")
            return 0
        time.sleep(0.1)
    print("no warning window found", file=sys.stderr)
    return 1


class MOUSEINPUT(ctypes.Structure):
    _fields_ = [("dx", W.LONG), ("dy", W.LONG), ("mouseData", W.DWORD), ("dwFlags", W.DWORD),
                ("time", W.DWORD), ("dwExtraInfo", ctypes.c_size_t)]


class INPUT(ctypes.Structure):
    # the union's largest member (MOUSEINPUT) sets the size SendInput checks
    _fields_ = [("type", W.DWORD), ("mi", MOUSEINPUT)]


def move():
    event = INPUT(0, MOUSEINPUT(0, 0, 0, 0x0001, 0, 0))  # INPUT_MOUSE, MOUSEEVENTF_MOVE
    sent = u32.SendInput(1, ctypes.byref(event), ctypes.sizeof(INPUT))
    print(f"sent {sent}")
    return 0 if sent == 1 else 1


if __name__ == "__main__":
    sys.exit({"click": click, "move": move}[sys.argv[1]]())
