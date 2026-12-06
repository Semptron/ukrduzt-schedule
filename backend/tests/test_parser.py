from pathlib import Path
from parser import (
    BELLS,
    ParseWarning,
    _extract_dates_from_text,
    clean_cell,
    detect_lesson_number,
    normalize_teacher_name,
    parse_cell_to_lesson,
    parse_schedule_pdf_detailed,
)


def test_clean_cell_normalizes_newlines_and_pipes():
    raw = "  Нарисна геом.\n  та інж. граф.,  |  лк.,\n Бабенко А. О.  "
    assert clean_cell(raw) == "Нарисна геом. та інж. граф., лк., Бабенко А. О."


def test_detect_lesson_number_explicit_and_fallback():
    assert detect_lesson_number(["24.11.2026", "3", "text"], fallback_counter=1) == 3
    assert detect_lesson_number(["24.11.2026", "2 пара", "text"], fallback_counter=1) == 2
    assert detect_lesson_number(["Вівторок", "", "text"], fallback_counter=5) == 5
    # fallback is clamped to MAX_LESSON_NUMBER (8): УкрДУЗТ має лише 8 пар,
    # тож лічильник, що вийшов за межі, обрізається до 8, а не до 9.
    assert detect_lesson_number(["Вівторок", "", "text"], fallback_counter=12) == 8


def test_parse_cell_standard_lesson():
    warnings: list[ParseWarning] = []
    item = parse_cell_to_lesson(
        date_str="24.11.2026",
        group="101-ЛЛГ-326",
        lesson_number=1,
        raw_text="Нарисна геом. та інж. граф., 2.123, лк., Бабенко А. О.",
        warnings=warnings,
    )
    assert item is not None
    assert item.date == "24.11.2026"
    assert item.group == "101-ЛЛГ-326"
    assert item.lesson_number == 1
    assert (item.time_start, item.time_end) == BELLS[1]
    assert item.subject == "Нарисна геом. та інж. граф."
    assert item.room == "2.123"
    assert item.lesson_type == "лк"
    assert item.teacher == "Бабенко А. О."
    assert warnings == []


def test_parse_cell_consultation_logs_warning():
    warnings: list[ParseWarning] = []
    item = parse_cell_to_lesson(
        date_str="29.11.2026",
        group="102-BTI-326",
        lesson_number=2,
        raw_text="інд. конс. Панчук О. В.",
        warnings=warnings,
    )
    assert item is not None
    assert item.lesson_type == "інд. конс."
    assert len(warnings) == 1
    assert warnings[0].reason == "missing_type_or_location"


def test_parse_cell_ignores_standalone_date_or_number():
    warnings: list[ParseWarning] = []
    assert parse_cell_to_lesson("24.11.2026", "101-ЛЛГ-326", 1, "24.11.2026", warnings) is None
    assert parse_cell_to_lesson("24.11.2026", "101-ЛЛГ-326", 1, "3", warnings) is None
    assert warnings == []


def test_extract_dates_numeric_and_ukrainian_text():
    assert _extract_dates_from_text("24.11.2026") == ["24.11.2026"]
    assert _extract_dates_from_text("5 листопада 2026") == ["05.11.2026"]


def test_extract_dates_reversed_and_iso():
    # pdfplumber sometimes returns dates right-to-left: 6202.11.42 → 24.11.2026
    assert _extract_dates_from_text("6202.11.42") == ["24.11.2026"]
    # A genuine ISO date YYYY.MM.DD with a plausible academic year must NOT be
    # re-reversed into a garbage date.
    assert _extract_dates_from_text("2026.11.24") == ["24.11.2026"]
    # And an ISO date with a non-academic year should not be picked up at all.
    assert _extract_dates_from_text("1999.11.24") == []


def test_parse_schedule_pdf_detailed_text_fallback(tmp_path: Path):
    pdf_file = tmp_path / "sample.pdf"
    # Мінімальний валідний односторінковий PDF із текстовим рядком
    pdf_content = (
        "%PDF-1.4\n"
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n"
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] "
        "/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj\n"
        "4 0 obj << /Length 55 >> stream\n"
        "BT /F1 12 Tf 20 100 Td (101-LLG-326 24.11.2026 1 para) Tj ET\n"
        "endstream endobj\n"
        "5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n"
        "xref\n0 6\n0000000000 65535 f \n"
        "0000000009 00000 n \n0000000058 00000 n \n0000000115 00000 n \n"
        "0000000241 00000 n \n0000000346 00000 n \n"
        "trailer << /Size 6 /Root 1 0 R >>\nstartxref\n416\n%%EOF\n"
    )
    pdf_file.write_bytes(pdf_content.encode("latin-1"))

    parsed = parse_schedule_pdf_detailed(str(pdf_file))
    assert "lessons" in parsed and "warnings" in parsed


def test_parse_schedule_pdf_detailed_accepts_bytesio(tmp_path: Path):
    """The parser must accept an in-memory buffer (BytesIO) so the scraper
    can parse Cyrillic-named files without writing a colliding temp file."""
    import io
    pdf_content = (
        "%PDF-1.4\n"
        "1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"
        "2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n"
        "3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] "
        "/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj\n"
        "4 0 obj << /Length 55 >> stream\n"
        "BT /F1 12 Tf 20 100 Td (101-LLG-326 24.11.2026 1 para) Tj ET\n"
        "endstream endobj\n"
        "5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n"
        "xref\n0 6\n0000000000 65535 f \n"
        "0000000009 00000 n \n0000000058 00000 n \n0000000115 00000 n \n"
        "0000000241 00000 n \n0000000346 00000 n \n"
        "trailer << /Size 6 /Root 1 0 R >>\nstartxref\n416\n%%EOF\n"
    )
    buffer = io.BytesIO(pdf_content.encode("latin-1"))
    parsed = parse_schedule_pdf_detailed(buffer, filename="Розклад-2-курс-2026.pdf")
    assert "lessons" in parsed and "warnings" in parsed


def test_extract_year_from_filename_cyrillic():
    """Year inference must work on Cyrillic-named files."""
    from parser import _extract_year_from_filename
    assert _extract_year_from_filename("Розклад-2-курс_3-сем.pdf") is None
    assert _extract_year_from_filename("Розклад-2-курс-2026-2027.pdf") == "2027"
    assert _extract_year_from_filename("meh-1-kurs-26-27.pdf") == "2027"
    assert _extract_year_from_filename("sample.pdf") is None


def test_detect_lesson_number_rejects_ninth_pair():
    """УкрДУЗТ має лише 8 пар: '9' / '9 пара' не розпізнається як номер пари,
    а лічильник fallback обрізається до 8, а не до 9."""
    assert detect_lesson_number(["24.11.2026", "9", "text"], fallback_counter=1) == 1
    assert detect_lesson_number(["9 пара"], fallback_counter=1) == 1
    assert 9 not in BELLS  # у таблиці дзвінків немає 9-ї пари


def test_normalize_teacher_name_swaps_reversed_initials():
    """'О. В. Панчук' (initials first) is normalised to 'Панчук О. В.'."""
    assert normalize_teacher_name("О. В. Панчук") == "Панчук О. В."
    assert normalize_teacher_name("О.В. Панчук") == "Панчук О. В."
    # Three initials are handled too.
    assert normalize_teacher_name("О. В. П. Панчук") == "Панчук О. В. П."


def test_normalize_teacher_name_keeps_standard_form():
    assert normalize_teacher_name("Бабенко А. О.") == "Бабенко А. О."
    assert normalize_teacher_name("Панчук О.В.") == "Панчук О. В."


# ---------------------------------------------------------------------------
# Real-world PDF fixture
# ---------------------------------------------------------------------------
# A curator-uploaded schedule ("МЕХ 1 курс 24.11-02.12.2026.pdf") whose text is
# extracted right-to-left by pdfplumber: dates like "6202.11.42" → 24.11.2026
# and weekdays like "коротвіВ" → Вівторок. This guards the parser's reversed-
# text handling against regressions on the exact file a curator would send.

_FIXTURE = Path(__file__).parent / "fixtures" / "meh_1kurs_24.11-02.12.2026.pdf"


def test_parse_real_curator_pdf_extracts_all_dates_and_groups():
    """The real МЕХ 1 курс PDF parses cleanly: 9 dates, 4 groups, 8 teachers,
    106 lessons, 0 warnings, and every lesson has a room."""
    bundle = parse_schedule_pdf_detailed(_FIXTURE)
    lessons = bundle["lessons"]
    warnings = bundle["warnings"]

    # 9 weekdays × 1 page, 4 groups, mostly 5-7 pairs per day per group.
    assert len(lessons) == 106, f"expected 106 lessons, got {len(lessons)}"
    assert warnings == [], f"unexpected warnings: {warnings}"

    dates = sorted({l["date"] for l in lessons})
    assert dates == [
        "01.12.2026", "02.12.2026",
        "24.11.2026", "25.11.2026", "26.11.2026",
        "27.11.2026", "28.11.2026", "29.11.2026", "30.11.2026",
    ], dates

    groups = sorted({l["group"] for l in lessons})
    assert groups == [
        "101-ЛЛГ-з26", "102-ВТІ-з26", "103-ЕРТ-з26", "104-ТЕ-з26",
    ], groups

    teachers = sorted({l["teacher"] for l in lessons if l["teacher"]})
    assert "Бабенко А. О." in teachers
    assert "Сніжко І. А." in teachers
    assert "Осмаєв О. А." in teachers
    assert "Казанко О. В." in teachers
    assert len(teachers) == 8, teachers

    # Every lesson must have a room and a lesson type on this file.
    assert all(l["room"] for l in lessons), "some lessons lost their room"
    assert all(l["lesson_type"] for l in lessons), "some lessons lost their type"
