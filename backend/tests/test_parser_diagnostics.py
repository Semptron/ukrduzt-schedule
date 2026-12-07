"""Tests for the parser's empty-result diagnostics.

When a PDF yields no lessons, the parser must explain WHY so the curator
isn't left guessing: a scanned/image PDF (no text layer, ≈0 chars) vs a text
PDF with a non-standard layout (chars present but no tables/lessons). The
diagnostic surfaces both in the ``warnings`` list and in the 422 detail the
upload endpoints return (see main.py). Minimal PDFs are synthesized with
reportlab so no binary fixture is needed.
"""

import io

from reportlab.lib.pagesizes import A4
from reportlab.pdfgen import canvas

from parser import parse_schedule_pdf_detailed


def _blank_pdf() -> bytes:
    """A single blank page — no text layer, like a scanned/image PDF."""
    buf = io.BytesIO()
    c = canvas.Canvas(buf, pagesize=A4)
    c.showPage()
    c.save()
    return buf.getvalue()


def _text_pdf(lines: list[str]) -> bytes:
    """A text PDF whose content matches no schedule patterns (Latin text)."""
    buf = io.BytesIO()
    c = canvas.Canvas(buf, pagesize=A4)
    y = 720
    for line in lines:
        c.drawString(72, y, line)
        y -= 16
    c.showPage()
    c.save()
    return buf.getvalue()


def _structural_reasons(bundle: dict) -> list[str]:
    """Reasons of warnings with no date — the parser's structural diagnostics."""
    return [w["reason"] for w in bundle["warnings"] if not w.get("date")]


def test_image_only_pdf_diagnostic():
    # Blank page → 0 chars → the "scan / image, no text layer" diagnostic.
    bundle = parse_schedule_pdf_detailed(io.BytesIO(_blank_pdf()), filename="scan.pdf")
    assert bundle["lessons"] == []
    reasons = _structural_reasons(bundle)
    assert reasons, "expected a structural diagnostic warning for an image-only PDF"
    assert "текстового шару" in reasons[0] or "скан" in reasons[0]


def test_non_standard_layout_diagnostic():
    # Text present (>50 chars) but no dates/lessons → "non-standard layout".
    bundle = parse_schedule_pdf_detailed(
        io.BytesIO(
            _text_pdf(
                [
                    "This is a plain text PDF with no schedule tables,",
                    "no dates, no lesson numbers and no teachers at all.",
                    "It is just prose, so the parser must explain that",
                    "the layout is non-standard rather than staying silent.",
                ]
            )
        ),
        filename="prose.pdf",
    )
    assert bundle["lessons"] == []
    reasons = _structural_reasons(bundle)
    assert reasons, "expected a structural diagnostic warning for an unrecognized layout"
    assert "нестандартний" in reasons[0]
