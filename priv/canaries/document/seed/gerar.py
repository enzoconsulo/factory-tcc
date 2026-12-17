"""Builds relatorio.docx from data/report.json. Today it only writes the title and the first paragraph."""
import json

from docx import Document
from docx.shared import Pt


def main():
    with open("data/report.json") as fh:
        report = json.load(fh)

    doc = Document()
    title = doc.add_paragraph()
    run = title.add_run(report["title"])
    run.bold = True
    run.font.size = Pt(20)
    run.font.name = "Calibri"

    for text in report["sections"][0]["paragraphs"]:
        para = doc.add_paragraph()
        body = para.add_run(text)
        body.font.name = "Calibri"
        body.font.size = Pt(11)

    doc.save("relatorio.docx")


if __name__ == "__main__":
    main()
