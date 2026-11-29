"""Tests for the home-screen widget payload builder (widget_endpoint.py).

Pure-function tests: they call build_widget_payload with synthetic lesson dicts
and a fixed server_now, so there is no FastAPI / DB / clock involved. The route
in main.py is a thin wrapper over query_lessons + this helper, so covering the
selection logic here is sufficient.
"""

from __future__ import annotations

from datetime import datetime

from widget_endpoint import build_widget_payload


def _lesson(
    *,
    date="29.11.2026",
    time_start="10:00",
    time_end="11:20",
    subject="Нарисна геометрія",
    lesson_type="лк",
    room="2.123",
    teacher="Бабенко А. О.",
):
    return {
        "date": date,
        "time_start": time_start,
        "time_end": time_end,
        "subject": subject,
        "lesson_type": lesson_type,
        "room": room,
        "teacher": teacher,
        "group_name": "101-ЛЛГ-з26",
    }


def test_no_lessons_returns_empty():
    out = build_widget_payload([], server_now=datetime(2026, 11, 29, 8, 0, 0))
    assert out == {"has_lesson": False, "next_lesson": None}


def test_picks_today_upcoming_lesson():
    # 29.11.2026 is a Sunday; "now" is 09:00 Kyiv (07:00 UTC). The 10:00 lesson
    # is the next upcoming one.
    out = build_widget_payload(
        [_lesson(time_start="10:00")],
        server_now=datetime(2026, 11, 29, 7, 0, 0),
    )
    assert out["has_lesson"] is True
    nxt = out["next_lesson"]
    assert nxt["subject"] == "Нарисна геометрія"
    assert nxt["time_start"] == "10:00"
    assert nxt["time_end"] == "11:20"
    assert nxt["room"] == "2.123"
    assert nxt["starts_in"].startswith("через ")


def test_skips_lesson_that_already_started_today():
    out = build_widget_payload(
        [_lesson(time_start="10:00")],
        server_now=datetime(2026, 11, 29, 10, 30, 0),  # 12:30 Kyiv
    )
    assert out["has_lesson"] is False


def test_picks_chronologically_next_among_many():
    lessons = [
        _lesson(date="29.11.2026", time_start="09:00", subject="Ранкова"),
        _lesson(date="29.11.2026", time_start="12:00", subject="Полуденна"),
        _lesson(date="30.11.2026", time_start="10:00", subject="Завтрашня"),
    ]
    out = build_widget_payload(
        lessons,
        server_now=datetime(2026, 11, 29, 8, 0, 0),  # 10:00 Kyiv
    )
    # 09:00 today already started (now=10:00 Kyiv), so 12:00 today is next.
    assert out["next_lesson"]["subject"] == "Полуденна"


def test_starts_in_minutes_under_an_hour():
    out = build_widget_payload(
        [_lesson(time_start="10:30")],
        server_now=datetime(2026, 11, 29, 8, 25, 0),  # 10:25 Kyiv
    )
    # 10:30 - 10:25 = 5 min
    assert out["next_lesson"]["starts_in"] == "через 5 хв"


def test_starts_in_zero_minutes_at_exact_boundary():
    # A lesson whose start equals "now" is treated as already started (<=),
    # so there is no upcoming lesson to show.
    out = build_widget_payload(
        [_lesson(time_start="10:25")],
        server_now=datetime(2026, 11, 29, 8, 25, 0),  # 10:25 Kyiv
    )
    assert out["has_lesson"] is False


def test_starts_in_hours_and_minutes():
    out = build_widget_payload(
        [_lesson(time_start="13:30")],
        server_now=datetime(2026, 11, 29, 8, 0, 0),  # 10:00 Kyiv
    )
    # 13:30 - 10:00 = 3h30m
    assert out["next_lesson"]["starts_in"] == "через 3 год 30 хв"


def test_starts_in_whole_hours_drops_minutes():
    out = build_widget_payload(
        [_lesson(time_start="13:00")],
        server_now=datetime(2026, 11, 29, 8, 0, 0),  # 10:00 Kyiv
    )
    assert out["next_lesson"]["starts_in"] == "через 3 год"


def test_starts_in_days_when_more_than_a_day_away():
    out = build_widget_payload(
        [_lesson(date="02.12.2026", time_start="10:00")],
        server_now=datetime(2026, 11, 29, 8, 0, 0),  # 10:00 Kyiv on 29.11
    )
    # 02.12 10:00 Kyiv - 29.11 10:00 Kyiv = 3 days
    assert out["next_lesson"]["starts_in"] == "через 3 дн"


def test_ignores_lessons_with_unparseable_date():
    lessons = [
        _lesson(date="not-a-date", time_start="10:00"),
        _lesson(date="30.11.2026", time_start="10:00", subject="Валідна"),
    ]
    out = build_widget_payload(
        lessons,
        server_now=datetime(2026, 11, 29, 8, 0, 0),
    )
    assert out["next_lesson"]["subject"] == "Валідна"


def test_handles_iso_date_format():
    out = build_widget_payload(
        [_lesson(date="2026-11-29", time_start="10:00")],
        server_now=datetime(2026, 11, 29, 7, 0, 0),
    )
    assert out["has_lesson"] is True
    assert out["next_lesson"]["date"] == "2026-11-29"


def test_missing_subject_falls_back_to_placeholder():
    out = build_widget_payload(
        [_lesson(subject="")],
        server_now=datetime(2026, 11, 29, 7, 0, 0),
    )
    assert out["next_lesson"]["subject"] == "Пара"
