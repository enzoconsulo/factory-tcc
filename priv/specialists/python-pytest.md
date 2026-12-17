---
id: python-pytest
version: 2
origin: "official pytest/pandas documentation (consulted 2026-10-29), plus cross-cutting themes from affaan-m/everything-claude-code skills/python-testing/ (MIT, reviewed — the same repository's python-patterns has an error, do not copy it) and PatrickJS/awesome-cursorrules (CC0)"
license: "public pytest/pandas documentation; cross-cutting themes MIT (everything-claude-code python-testing) and CC0 (awesome-cursorrules)"
reviewed: 2026-10-29
remove-when: "no active project uses Python/pytest, or the per-version metric shows no gain over 10 tasks"
proof: "uv run pytest"
labels: pytest
---

## Environment

- `uv` for the environment and dependencies (`uv venv`, `uv add`, `uv run pytest`); do not
  mix with manual `pip`/`virtualenv` in the same project — the two lockfiles diverge.
- Adopting the project manager makes the dependency source single: `pyproject.toml` (a
  `dev` dependency group for test tools). A legacy artefact that states the same thing a
  second way (a requirements file, a README setup line that tells the reader to install by
  hand and activate an environment) is migrated into `pyproject.toml` and then DELETED or
  rewritten in the same change, not left beside it; the docs end up with one setup path
  (`uv sync`, `uv run pytest`). Before finishing, search the repository for the old setup
  instructions: leaving the starter's version in place is the usual miss.
- A test never depends on the network: an external HTTP call is a double (`monkeypatch` on
  the function that makes it, or a fixture that swaps the client); CI without network must
  not fail because of it.

## Fixtures and isolation

- `tmp_path`/`tmp_path_factory` for any file the test creates — never write into the
  project directory or to a fixed system path.
- `monkeypatch` for an environment variable, `sys.argv`, a module attribute or `cwd`; it
  undoes itself automatically at the end of the test, unlike setting and forgetting.
- A fixture with the NARROWEST scope that solves the case (`function` by default);
  `session`/`module` scope only when the state is immutable across tests — otherwise one
  test contaminates the next.
- Parametrize (`@pytest.mark.parametrize`) instead of a loop inside the test: each
  combination shows up as its own case in the report, and one failure does not hide the
  others.

## CLI and data

- A CLI test uses `capsys` to check standard output/error, or `subprocess.run` with
  `capture_output=True` when the process really must start separately (then it starts the
  real binary, not a mock of the function).
- Comparing a `DataFrame` uses `pandas.testing.assert_frame_equal` (with `check_like=True`
  when row/column order is not part of the contract) — comparing cell by cell or with a
  bare `==` masks a type/index difference and does not fail where it should.
- A test does not assume file/directory read order; sort explicitly before comparing.

## Production

- Never `assert` in production code outside tests: with `python -O` every assertion
  silently disappears, and the validation that seemed to exist never ran. Use an explicit
  exception (`raise ValueError(...)`) for an invariant that must survive in production.
