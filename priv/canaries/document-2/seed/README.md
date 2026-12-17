# manual

The welcome manual of a coworking space, generated from the content in `data/manual.json` (title,
author, sections with paragraphs, bullets and numbered steps, a rates table and an annex).
`assets/selo.png` is the space's seal.

- `gerar.py`: the generator. `python gerar.py` writes `manual.docx` with python-docx. Today it
  only writes the title and the first section.
- `data/manual.json`: the content. Edit the content there, not in the generator.

The manual is printed and handed to every new member, and a `.md` copy goes on the intranet.
