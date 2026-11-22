# shelter

The front desk app of a small animal shelter: volunteers register the foster families that take
cats and dogs home until they are adopted. Python 3 and `tkinter` (the standard library; nothing
else is installed on the desk computers, which run Windows, and one Mac in the vet room).
`python app.py` opens it.

- `shelter/main_window.py`: the families list, the window the app opens with. Done and in use; its
  "Register a family" button calls `register.open_register(root, on_saved=...)`.
- `shelter/register.py`: the window to register a family. A stub today, still to build.
- `shelter/theme.py`: the shelter's colours and fonts.
- `shelter/records.py`: the families file, kept on the shelter's shared drive.
  - `load_families()` answers every family, a list of dicts.
  - `save_family(family)` validates and appends one family and answers it with its `id`. The file
    sits on the shared drive, reached over the front desk Wi-Fi: a save takes 2 to 6 seconds.
    A rejected family raises `RecordsError`, which carries the `field` at fault (or `None`) and a
    `message`, for instance `RecordsError("phone", "this phone is already registered")`.
  - A family: `name`, `phone`, `email`, `address`, `species` (`cats`, `dogs` or `both`),
    `max_animals` (1 to 4), `has_garden` (bool) and `notes` (free text, several lines).

`SHELTER_SHARE` points to the folder of the families file (default: the current folder).
