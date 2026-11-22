"""The families list: the window the front desk app opens with."""

import tkinter as tk

from shelter import records, register, theme


class MainWindow:
    def __init__(self, root):
        self.root = root
        root.title("Shelter - foster families")
        root.geometry("720x480")
        root.resizable(False, False)
        root.configure(bg=theme.COLORS["panel"])

        tk.Label(root, text="Foster families", font=theme.FONTS["title"],
                 bg=theme.COLORS["panel"], fg=theme.COLORS["text"]).place(x=16, y=12)
        self.count = tk.Label(root, bg=theme.COLORS["panel"], fg=theme.COLORS["muted"])
        self.count.place(x=16, y=44)
        self.listbox = tk.Listbox(root, font=theme.FONTS["body"], bg="white")
        self.listbox.place(x=16, y=72, width=688, height=340)
        self.error = tk.Label(root, bg=theme.COLORS["panel"], fg="#c62828")
        self.error.place(x=16, y=420)
        tk.Button(root, text="Register a family", bg=theme.COLORS["accent"], fg="white",
                  command=self.open_register).place(x=560, y=420, width=144)
        self.refresh()

    def open_register(self):
        register.open_register(self.root, on_saved=self.refresh)

    def refresh(self):
        try:
            families = records.load_families()
        except OSError as exc:
            self.error.config(text=f"Could not read the families file: {exc}")
            return
        self.listbox.delete(0, tk.END)
        for f in families:
            self.listbox.insert(tk.END, f"{f['name']}  -  {f['species']}, up to {f['max_animals']}  -  {f['phone']}")
        self.count.config(text=f"{len(families)} families")


def main():
    root = tk.Tk()
    MainWindow(root)
    root.mainloop()
