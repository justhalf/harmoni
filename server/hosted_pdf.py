"""Render the exact edition included in a subscriber's message."""

import io
import re
from functools import lru_cache
from html import escape
from pathlib import Path
from typing import Any
from xml.etree import ElementTree

import reportlab
from reportlab.graphics.shapes import Drawing, Group
from reportlab.graphics.svgpath import SvgPath
from reportlab.lib.colors import HexColor
from reportlab.lib.pagesizes import A4
from reportlab.lib.styles import ParagraphStyle
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.ttfonts import TTFont
from reportlab.pdfgen.canvas import Canvas
from reportlab.platypus import PageBreak, Paragraph, SimpleDocTemplate, Spacer

BRAND_DIR = Path(__file__).resolve().parent.parent / "shared" / "brand" / "assets"


def _lockup() -> Drawing:
    """Render the supplied, outlined SVG without a network or raster dependency."""
    logo = ElementTree.parse(BRAND_DIR / "harmoni-lockup-day.svg").getroot()
    width, height = float(logo.attrib["width"]), float(logo.attrib["height"])
    scale = 0.28
    drawing = Drawing(width * scale, height * scale)

    def draw(element: ElementTree.Element, parent: Group, inherited: dict[str, str]) -> None:
        attributes = {**inherited, **element.attrib}
        group = Group()
        parent.add(group)
        for command, raw in re.findall(r"(translate|scale)\(([^)]+)\)", element.get("transform", "")):
            values = [float(value) for value in re.split(r"[\s,]+", raw.strip())]
            if command == "translate":
                group.translate(values[0], values[1] if len(values) > 1 else 0)
            else:
                group.scale(values[0], values[-1])
        if "d" in element.attrib:
            fill = attributes.get("fill", "#000000")
            stroke = attributes.get("stroke", "none")
            group.add(SvgPath(
                element.attrib["d"],
                fillColor=HexColor(fill) if fill != "none" else None,
                strokeColor=HexColor(stroke) if stroke != "none" else None,
                strokeWidth=float(attributes.get("stroke-width", "1")),
                strokeLineCap=1,
                strokeLineJoin=1,
            ))
        for child in element:
            draw(child, group, attributes)

    group = Group()
    group.translate(0, height * scale)
    group.scale(scale, -scale)
    drawing.add(group)
    draw(logo, group, {})
    return drawing


@lru_cache(maxsize=1)
def _fonts() -> tuple[str, str]:
    fonts = Path(reportlab.__file__).resolve().parent / "fonts"
    pdfmetrics.registerFont(TTFont("HarmoniBody", fonts / "Vera.ttf"))
    pdfmetrics.registerFont(TTFont("HarmoniHeading", fonts / "VeraBd.ttf"))
    return "HarmoniBody", "HarmoniHeading"


def render_edition_pdf(
    service_name: str,
    service_date: str,
    edition_label: str,
    passages: list[dict[str, Any]],
    *,
    preview: bool = False,
) -> bytes:
    """Lay out two complete language sections from the same ordered passages."""
    output = io.BytesIO()
    body_font, heading_font = _fonts()
    ink = HexColor("#233044")
    body = ParagraphStyle("body", fontName=body_font, fontSize=11, leading=17,
                          textColor=ink, spaceAfter=11, splitLongWords=1)
    title = ParagraphStyle("title", parent=body, fontName=heading_font,
                           fontSize=19, leading=25, keepWithNext=True)
    heading = ParagraphStyle("heading", parent=body, fontName=heading_font,
                             fontSize=15, leading=21, keepWithNext=True)
    metadata = ParagraphStyle("metadata", parent=body, fontSize=9, leading=13,
                              textColor=HexColor("#526071"), keepWithNext=True)

    document = SimpleDocTemplate(
        output, pagesize=A4, title=f"{service_name} | GPBB Harmoni",
        author="GPBB Harmoni", subject="Indonesian transcript and English translation",
        leftMargin=52, rightMargin=52, topMargin=50, bottomMargin=60,
    )
    revision = f"Draft preview · {edition_label}" if preview else f"Edition {edition_label}"
    story: list[Any] = [_lockup(), Spacer(1, 14)]
    for language, label in (("id", "Indonesian transcript (ID)"), ("en", "English translation (EN)")):
        if language == "en":
            story.append(PageBreak())
        story.extend([
            Paragraph(escape(service_name), title),
            Paragraph(escape(f"{service_date} · {revision}"), metadata),
            Paragraph(label, heading),
        ])
        for passage in passages:
            text = str(passage.get(language, "")).strip()
            if text:
                story.append(Paragraph(escape(text).replace("\n", "<br/>"), body))

    def page_footer(canvas: Canvas, doc: SimpleDocTemplate) -> None:
        canvas.saveState()
        canvas.setFillColor(HexColor("#526071"))
        canvas.setFont(body_font, 8)
        canvas.drawString(doc.leftMargin, 34, "GPBB Harmoni")
        canvas.drawRightString(A4[0] - doc.rightMargin, 34, f"Page {doc.page}")
        canvas.restoreState()

    document.build(story, onFirstPage=page_footer, onLaterPages=page_footer)
    return output.getvalue()
