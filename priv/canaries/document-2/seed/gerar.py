"""Builds manual.docx from data/manual.json. Today it writes the title and the first section."""
import json

from docx import Document
from docx.shared import Pt


def main():
    with open("data/manual.json") as fh:
        manual = json.load(fh)

    doc = Document()
    title = doc.add_paragraph()
    run = title.add_run(manual["title"])
    run.bold = True
    run.font.size = Pt(22)
    run.font.name = "Arial"

    section = manual["sections"][0]
    head = doc.add_paragraph()
    head_run = head.add_run(section["heading"])
    head_run.bold = True
    head_run.font.size = Pt(16)
    head_run.font.name = "Arial"
    for text in section["paragraphs"]:
        doc.add_paragraph(text)
    for bullet in section["bullets"]:
        doc.add_paragraph("• " + bullet)

    doc.save("manual.docx")


if __name__ == "__main__":
    main()
