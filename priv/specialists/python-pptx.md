---
id: python-pptx
version: 2
origin: "official python-pptx documentation (consulted 2026-10-29), plus the rejections of the two decks the factory already generated and affaan-m/everything-claude-code skills/python-patterns/ (MIT) only as a topic index"
license: "public python-pptx documentation; topic index MIT (everything-claude-code)"
reviewed: 2026-11-01
remove-when: "no active project generates a deck with python-pptx, or the per-version metric shows no gain over 10 tasks"
proof: "the deck generator run from scratch with the project's verifier, e.g. `uv run python gerar.py --verificar`"
labels: python-pptx
---

## Text and formatting

- `run.text = "..."` preserves the `run`'s font, size, color and bold; `text_frame.text
  = "..."` erases EVERYTHING and recreates a single run with the placeholder's default
  formatting. To change only the text of an already formatted run, assign to `run.text`,
  never to the `text_frame`.
- A solid color is `RGBColor.from_string("RRGGBB")` — without a leading `#`; with the `#`
  the value is rejected or misread, depending on the version.
- The library does NOT measure text against the box: a long paragraph can overflow the
  placeholder with no error at all, because there is no layout engine behind the generated
  `.pptx`. Whoever generates must limit lines/characters per box (or shrink the font)
  before writing, and check by rendering — the library does not warn.

## Layout

- The slide title ALWAYS goes in `slide.shapes.title` (placeholder), never in
  `add_textbox`: a loose box does not count as a title. Body and image also go in the
  layout's placeholders (`slide.placeholders`), which already carry the theme's position,
  font and color.
- Speaker notes go in `slide.notes_slide.notes_text_frame.text`, not in the slide body.

- Read the data source (JSON/CSV/text) with an explicit `encoding="utf-8"`:
  `open(..., encoding="utf-8")` or `Path.read_text(encoding="utf-8")`. On Windows the
  default is cp1252, the deck text comes out corrupted and the verifier reports missing
  text.

## Verification

- Proof that the deck is right is not just "the script raised no exception": render with
  LibreOffice (`soffice --headless --convert-to pdf`) and then to an image, and check the
  image — it is the only way to catch text that overflowed the box or an empty placeholder.
- Also read the generated `.pptx` (reopen it with `python-pptx` and walk `slide.shapes`) to
  confirm that all expected text is in the expected place, not just that the file opened.
- No slide ships with "lorem ipsum", "TODO", "placeholder" or a generic theme title: it is
  a sign of unreplaced content.

## Proof

- The generator runs from scratch with the project's own verifier, for example `uv run
  python gerar.py --verificar`, covering the checks above (text, layout, render) — not just
  "the `.pptx` was created".
