---
id: document
version: 2
origin: "official python-docx 1.2 documentation (user/styles-using, user/styles-understanding, user/documents, user/hdrftr, api/document, api/section; consulted 2026-11-01). Table of contents/fields, image alt text and document language were NOT confirmed in the documentation and were left out. \"Bold with a larger font does not create a heading\" is NOT in the library documentation (it is Word behavior: navigation comes from the heading style); kept as a practice, unconfirmed"
license: "public python-docx documentation (MIT); distilled text, not copied"
reviewed: 2026-11-07
remove-when: "no active project generates a text document with python-docx, or the per-version metric shows no gain over 10 tasks"
proof: "the document generator run from scratch with the project's verifier, which reopens the .docx and checks styles, expected text and metadata"
labels: python-docx, markdown
---

## Structure and styles

- Title and hierarchy come from styles: `document.add_heading(text, level)` applies
  `Title` (level 0) and `Heading 1..9`; outside 0-9 it raises `ValueError`. Bold with a
  larger font does NOT create a heading: the document loses navigation and structure.
- Paragraphs and lists use a named style (`add_paragraph(text, style="List Bullet")`),
  not direct run-by-run formatting. The same goes for a table (`add_table(..., style=...)`):
  without `style`, it inherits the document's default style.
- Built-in style names are the English ones, even with a localized Word. A style missing
  from the starting template fails on lookup (`KeyError`): check the name in
  `document.styles` before using it.
- The body font is set once on the `Normal` style
  (`document.styles["Normal"].font.name`/`.size`). Inheritance follows `base_style` and only
  covers what the style does not define: `Title` and `Heading n` may carry the template's own
  font, so set theirs on the style too if the document asks for a single font. Every font
  assignment in the generator targets a style object; one that targets a run, or sits in a
  loop over runs, spreads inconsistency and is the pattern to remove.
- A page break is explicit: `document.add_page_break()` (creates a paragraph holding only
  the break). Do not simulate it with empty paragraphs.
- An image with neither width nor height enters at native size and can overflow the page;
  pass only `width` (the height keeps the proportion).

## Metadata

- The library does NOT fill in the document properties on its own: the file comes out with
  the default template's values. The properties object (`document.core_properties`) has
  title and author fields: fill both on every generated file, from the same data that feeds
  the content, never from a constant in the code.
- Header and footer have a per-section API: `section.header`/`section.footer` (and
  `first_page_header`, `even_page_header`) accept `add_paragraph`/`add_table`. They inherit
  from the previous section until `is_linked_to_previous = False`; going back to `True`
  erases the content without warning.
- Opening and saving with the same path overwrites the original without warning: generate
  into a new file.

## Derivatives

- `.md` and `.pdf` derived from the `.docx` start from the same content source; generate
  all three from the same data, do not convert one into another by hand. The PDF only proves
  layout once rendered (for example `soffice --headless --convert-to pdf`).

## Verification

- Reopening with `Document(path)` proves the file opens, not that it is right. Reread and
  check: paragraphs by style (count of `Heading 1`, `List Bullet`), expected text present,
  `core_properties` filled in.
- No `TODO`, `lorem ipsum` or generic template title may remain in the text read back.
- An empty table or a heading with no body below it is unreplaced content: count rows and
  paragraphs per section.
