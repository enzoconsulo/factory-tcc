"""Builds saida.pptx from data/talk.json. Today it only makes the title slide."""
import json

from pptx import Presentation
from pptx.dml.color import RGBColor
from pptx.util import Inches, Pt

BRAND = "1F6FEB"


def main():
    with open("data/talk.json") as fh:
        talk = json.load(fh)

    prs = Presentation()
    slide = prs.slides.add_slide(prs.slide_layouts[6])
    box = slide.shapes.add_textbox(Inches(0.5), Inches(2.5), Inches(9), Inches(1.5))
    box.text_frame.text = talk["title"]
    run = box.text_frame.paragraphs[0].runs[0]
    run.font.size = Pt(36)
    run.font.color.rgb = RGBColor.from_string(BRAND)

    prs.save("saida.pptx")


if __name__ == "__main__":
    main()
