"""Builds saida.pptx from data/curso.json. Today it only makes the title slide."""
import json

from pptx import Presentation
from pptx.dml.color import RGBColor
from pptx.util import Inches, Pt


def main():
    with open("data/curso.json") as fh:
        course = json.load(fh)

    prs = Presentation()
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    box = slide.shapes.add_textbox(Inches(0.5), Inches(2.5), Inches(9), Inches(1.5))
    box.text_frame.text = course["title"]
    run = box.text_frame.paragraphs[0].runs[0]
    run.font.size = Pt(36)
    run.font.color.rgb = RGBColor(0x2E, 0x7D, 0x32)

    prs.save("saida.pptx")


if __name__ == "__main__":
    main()
