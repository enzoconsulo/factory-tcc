---
id: deck-design
version: 1
origin: "rewritten for .pptx decks from affaan-m/everything-claude-code .agents/skills/frontend-slides/SKILL.md @d2ef2680594f9a17526a6e1a2e18b3d242c5d17b (density limits per slide, split instead of shrinking, legibility; fetched 2026-11-09 via raw.githubusercontent.com as a summary, so the wording is original; its HTML/CSS viewport, navigation and animation parts, the missing STYLE_PRESETS.md and the external web fonts are not reproduced). Contrast figures are from WCAG 2.2 success criterion 1.4.3 and its relative-luminance definition."
license: "MIT (everything-claude-code); WCAG 2.2 cited as facts"
reviewed: 2026-11-09
remove-when: "decks generated with and without this entry show the same bullets per slide, smallest font, contrast and notes content, or the factory stops generating presentations"
proof: "the deck generator's verifier fails a slide with more than six bullets, a font under 18 pt or a text/background contrast under 4.5:1, and every slide has notes"
labels: pptx, python-pptx
---

## Scope

How a deck LOOKS and reads from the back of a room; the library calls (placeholders, notes,
pictures) are in `python-pptx`. A slide is a prompt for the speaker, not the speaker's script.

## One idea per slide

- A content slide has one title and at most 6 short bullets (about 10 words each) or one
  picture or one chart. A 7th bullet, or a bullet that wraps to three lines, means the slide
  is two slides: SPLIT it. Shrinking the text to fit is the wrong fix.
- The title states the point as a sentence ("Churn fell to 3.1% after the fix"), not the
  topic ("Churn"). Read only the titles in order: they should tell the story.
- Paragraphs, caveats and the explanation go in the speaker notes
  (`slide.notes_slide.notes_text_frame.text`), written as what the speaker says, not repeated
  slide text. A slide with a wall of text and empty notes has the content in the wrong place.

## Size and hierarchy

- Rule of thumb for a projector or TV: body 24 pt or larger, title 32 pt or larger, nothing
  under 18 pt, not even a source line. Check every `Pt(...)` literal and every shrink
  floor in the code.
- Make three levels visible with size and weight (title, body, secondary), not with five
  fonts. At most two font families, both installed where the deck is shown (a missing font is
  silently replaced and the text reflows).

## Contrast

- WCAG 1.4.3: 4.5:1 for normal text, 3:1 for large text (18 pt, or 14 pt bold). Ratio =
  (L1 + 0.05) / (L2 + 0.05), where L = 0.2126 R + 0.7152 G + 0.0722 B over the linearised
  channels (c / 12.92 if c <= 0.04045, else ((c + 0.055) / 1.055) ^ 2.4).
- A brand colour read from data is not safe by default: a light yellow title on white is about
  1.6:1. Compute the ratio in the generator and fall back to a dark colour (or refuse) when it
  is under the limit. Never grey text on a white background for "secondary" lines.

## Pictures and charts

- One message per chart, direct labels, a title that is the takeaway. Give each picture alt
  text; python-pptx has no API for it, so set `descr` on the picture's `cNvPr`
  (`pic._element.nvPicPr.cNvPr.set("descr", text)`).

## Verify

- The verifier counts bullets and words per slide, reads font sizes, checks the contrast
  and that notes exist, and exits non-zero; then render with LibreOffice and look at the pages.
