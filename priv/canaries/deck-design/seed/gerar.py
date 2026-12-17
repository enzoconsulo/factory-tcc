"""Generates the Line 14 review deck from data/review.json (python-pptx)."""
import json
import sys

from pptx import Presentation
from pptx.dml.color import RGBColor
from pptx.util import Pt


def load():
    with open("data/review.json") as f:
        return json.load(f)


def build(data):
    prs = Presentation()
    slide = prs.slides.add_slide(prs.slide_layouts[0])
    slide.shapes.title.text = data["title"]
    slide.placeholders[1].text = data["subtitle"]
    subtitle_run = slide.placeholders[1].text_frame.paragraphs[0].runs[0]
    subtitle_run.font.size = Pt(20)
    subtitle_run.font.name = "Arial"
    for section in data["sections"]:
        slide = prs.slides.add_slide(prs.slide_layouts[1])
        slide.shapes.title.text = section["topic"]
        title_run = slide.shapes.title.text_frame.paragraphs[0].runs[0]
        title_run.font.size = Pt(28)
        title_run.font.name = "Times New Roman"
        title_run.font.color.rgb = RGBColor.from_string("BBBBBB")
        frame = slide.placeholders[1].text_frame
        frame.text = section["points"][0]
        for point in section["points"][1:]:
            para = frame.add_paragraph()
            run = para.add_run()
            run.text = point
            run.font.size = Pt(11)
            run.font.name = "Comic Sans MS"
            run.font.color.rgb = RGBColor.from_string("BBBBBB")
    prs.save("saida.pptx")


if __name__ == "__main__":
    build(load())
