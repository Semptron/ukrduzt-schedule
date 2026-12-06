"""Tests for the data-quality helpers in quality.py."""

from __future__ import annotations

from datetime import date

from quality import (
    is_valid_group,
    is_valid_teacher,
    pdf_date_status,
    quality_report,
    sanitize_lesson,
    sanitize_lessons,
    stale_lesson_warning,
)


def _lesson(**overrides) -> dict:
    base = {
        "date": "24.11.2026",
        "group": "101-ЛЛГ-з26",
        "lesson_number": 1,
        "time_start": "09:00",
        "time_end": "10:20",
        "subject": "Нарисна геометрія",
        "room": "2.123",
        "lesson_type": "лк",
        "teacher": "Бабенко А. О.",
        "meeting_url": None,
    }
    base.update(overrides)
    return base


# --- is_valid_group ----------------------------------------------------------

def test_is_valid_group_accepts_real_codes():
    assert is_valid_group("101-ЛЛГ-з26")
    assert is_valid_group("201-ІКСТ-з25")
    assert is_valid_group("304-МЕ")


def test_is_valid_group_rejects_noise():
    assert not is_valid_group(None)
    assert not is_valid_group("")
    assert not is_valid_group("загальний потік")
    assert not is_valid_group("потік")
    assert not is_valid_group("1 курс")
    assert not is_valid_group("економічний факультет")


# --- is_valid_teacher --------------------------------------------------------

def test_is_valid_teacher_accepts_names():
    assert is_valid_teacher("Бабенко А. О.")
    assert is_valid_teacher("Близнюк І. П.")


def test_is_valid_teacher_rejects_garbage():
    assert not is_valid_teacher(None)
    assert not is_valid_teacher("")
    assert not is_valid_teacher("https://zoom.us/j/123?pwd=xyz")
    assert not is_valid_teacher("2.123б")
    assert not is_valid_teacher("аб")  # too short
    assert not is_valid_teacher("a" * 80)  # too long


# --- sanitize_lesson ---------------------------------------------------------

def test_sanitize_lesson_strips_subject_noise():
    item = sanitize_lesson(_lesson(subject="Нарисна геометрія, лк"))
    assert item is not None
    assert "лк" not in item["subject"]
    assert item["subject"] == "Нарисна геометрія"


def test_sanitize_lesson_returns_none_for_invalid_group():
    assert sanitize_lesson(_lesson(group="потік")) is None


def test_sanitize_lesson_extracts_room_from_subject():
    item = sanitize_lesson(_lesson(subject="Фізика 3.101", room=None))
    assert item is not None
    assert item["room"] == "3.101"
    assert "3.101" not in item["subject"]


def test_sanitize_lesson_extracts_teacher_from_subject():
    item = sanitize_lesson(
        _lesson(subject="Вища математика Трикоз Л. В.", teacher=None)
    )
    assert item is not None
    assert item["teacher"] == "Трикоз Л. В."
    assert "Трикоз" not in item["subject"]


# --- sanitize_lessons (dedup) ------------------------------------------------

def test_sanitize_lessons_deduplicates_identical_pairs():
    lessons = [
        _lesson(),
        _lesson(),  # exact duplicate
        _lesson(teacher="Близнюк І. П."),  # different teacher → kept
    ]
    cleaned = sanitize_lessons(lessons)
    assert len(cleaned) == 2


# --- quality_report ----------------------------------------------------------

def test_quality_report_counts():
    items = [
        _lesson(),
        _lesson(teacher=None),
        _lesson(group="201-ІКСТ-з25", teacher="Близнюк І. П."),
    ]
    report = quality_report(items)
    assert report["lessons"] == 3
    assert report["groups"] == 2
    assert report["teachers"] == 2  # Бабенко + Близнюк
    assert report["with_room"] == 3
    assert report["with_teacher"] == 2
    assert 0 < report["teacher_coverage"] < 1


# --- stale_lesson_warning ---------------------------------------------------

_TODAY = date(2026, 12, 2)


def test_stale_warning_none_when_schedule_is_current():
    # Newest date is today → no warning.
    items = [_lesson(date="24.11.2026"), _lesson(date="02.12.2026")]
    assert stale_lesson_warning(items, today=_TODAY) is None


def test_stale_warning_none_when_future_schedule():
    items = [_lesson(date="01.06.2027")]
    assert stale_lesson_warning(items, today=_TODAY) is None


def test_stale_warning_when_whole_schedule_is_old():
    # Newest date is 40 days before today → warn, and mention the date.
    items = [_lesson(date="01.10.2026")]  # 2026-10-01, >30d before 2026-12-02
    msg = stale_lesson_warning(items, today=_TODAY)
    assert msg is not None
    assert "01.10.2026" in msg
    assert "старий" in msg


def test_stale_warning_boundary_30_days():
    # Exactly 30 days before today → NOT stale (strictly less-than 30 triggers).
    items = [_lesson(date="02.11.2026")]  # exactly 30 days before 2026-12-02
    assert stale_lesson_warning(items, today=_TODAY) is None
    # 31 days before → stale.
    items_old = [_lesson(date="01.11.2026")]
    assert stale_lesson_warning(items_old, today=_TODAY) is not None


def test_stale_warning_picks_newest_date():
    # One old + one current → newest is current → no warning.
    items = [_lesson(date="01.01.2020"), _lesson(date="02.12.2026")]
    assert stale_lesson_warning(items, today=_TODAY) is None


def test_stale_warning_none_on_empty_or_unparseable():
    assert stale_lesson_warning([], today=_TODAY) is None
    assert stale_lesson_warning([_lesson(date="not-a-date")], today=_TODAY) is None


def test_stale_warning_defaults_to_real_today():
    # No today injected → uses date.today(); just assert it returns None for
    # a clearly-future schedule (no crash, type-correct).
    items = [_lesson(date="01.06.2099")]
    assert stale_lesson_warning(items) is None


# --- pdf_date_status --------------------------------------------------------

def test_pdf_status_active_when_current_or_future():
    assert pdf_date_status([_lesson(date="02.12.2026")], today=_TODAY) == "active"
    assert pdf_date_status([_lesson(date="01.06.2027")], today=_TODAY) == "active"


def test_pdf_status_archive_when_all_past():
    assert pdf_date_status([_lesson(date="01.01.2020")], today=_TODAY) == "archive"


def test_pdf_status_active_when_mixed_past_and_future():
    items = [_lesson(date="01.01.2020"), _lesson(date="02.12.2026")]
    assert pdf_date_status(items, today=_TODAY) == "active"


def test_pdf_status_archive_on_empty_or_unparseable():
    assert pdf_date_status([], today=_TODAY) == "archive"
    assert pdf_date_status([_lesson(date="not-a-date")], today=_TODAY) == "archive"


def test_pdf_status_boundary_today_is_active():
    # A lesson dated exactly today → active (current semester still on).
    assert pdf_date_status([_lesson(date="02.12.2026")], today=_TODAY) == "active"


def test_pdf_status_defaults_to_real_today():
    # Clearly-future schedule → active regardless of the real run date.
    assert pdf_date_status([_lesson(date="01.06.2099")]) == "active"
