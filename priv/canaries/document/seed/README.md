# relatorio

The yearly sustainability report of a recycling cooperative, generated from the content in
`data/report.json` (title, author, sections with paragraphs and bullets, a results table and an
annex). `assets/logo.png` is the cooperative's logo.

- `gerar.py`: the generator. `python gerar.py` writes `relatorio.docx` with python-docx. Today it
  only writes the title and the first paragraph.
- `data/report.json`: the content. Edit the content there, not in the generator.

The report is opened in Word by the board and attached to e-mails as a `.md` for the website.
