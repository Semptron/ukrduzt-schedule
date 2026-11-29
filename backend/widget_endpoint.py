"""Home-screen widget endpoint for the Android "next lesson" widget.

The Android AppWidgetProvider polls a tiny endpoint to render the user's
*next* lesson on the home screen without opening the app. We deliberately keep
the payload minimal (subject, time window, room, type, and a "starts in N min"
hint) so the widget update over cellular is cheap and the RemoteViews layout
stays simple.

The heavy lifting (selecting the chronologically-next lesson that is today or
later, in Kyiv time) lives in the pure [build_widget_payload] helper so the
unit test exercises it without spinning up FastAPI. The route in main.py is a
thin wrapper: it loads lessons for the group, filters to today+future, and
calls this helper.
"""

from __future__ import annotations

from datetime import date, datetime, timedelta, timezone
from typing import Any


# Ukraine has had no DST since 2014-15; the offset is fixed at UTC+2. We store
# lesson times as Kyiv wallclock (naive strings), so comparing to "now" means
# we need a Kyiv wallclock "now" too — server time may be UTC on Render.
_KYIV_OFFSET = timedelta(hours=2)


def _kyiv_now(server_now: datetime | None = None) -> datetime:
    """Return the current Kyiv wallclock from a naive UTC datetime.

    ``server_now`` defaults to datetime.utcnow(); adding the Kyiv offset gives
    Kyiv wallclock. Used to decide which lesson is "next" regardless of the
    server's TZ.
    """
    base = server_now if server_now is not None else datetime.utcnow()
    if base.tzinfo is not None:
        # Already timezone-aware: convert to UTC then add Kyiv offset.
        base = base.astimezone(timezone.utc).replace(tzinfo=None)
    return base + _KYIV_OFFSET


def _parse_lesson_date(raw: str) -> date | None:
    """Parse the DB date string (ДД.ММ.РРРР) into a date, or None."""
    raw = (raw or "").strip()
    if not raw:
        return None
    for fmt in ("%d.%m.%Y", "%Y-%m-%d"):
        try:
            return datetime.strptime(raw, fmt).date()
        except ValueError:
            continue
    return None


def _parse_time(raw: str | None) -> str | None:
    """Return a trimmed 'HH:MM' string or None."""
    if not raw:
        return None
    t = raw.strip()
    return t or None


def build_widget_payload(
    lessons: list[dict[str, Any]],
    *,
    server_now: datetime | None = None,
) -> dict[str, Any]:
    """Pick the next upcoming lesson and return the widget payload.

    A lesson is "upcoming" if its date is today or later (Kyiv) AND, if it's
    today, its start time is in the future. We pick the chronologically nearest
    such lesson. Returns ``{"next_lesson": null, "has_lesson": false}`` when
    there is nothing to show so the widget can render "Пар немає" cleanly.
    """
    if not lessons:
        return {"has_lesson": False, "next_lesson": None}

    now = _kyiv_now(server_now)
    today = now.date()

    candidates: list[tuple[datetime, dict[str, Any]]] = []
    for lesson in lessons:
        ldate = _parse_lesson_date(lesson.get("date", ""))
        if ldate is None:
            continue
        start = _parse_time(lesson.get("time_start"))
        if start is None:
            continue
        try:
            start_dt = datetime.combine(ldate, datetime.strptime(start, "%H:%M").time())
        except ValueError:
            continue
        # Skip lessons that already started today (and earlier days entirely).
        if start_dt <= now:
            continue
        candidates.append((start_dt, lesson))

    if not candidates:
        return {"has_lesson": False, "next_lesson": None}

    candidates.sort(key=lambda pair: pair[0])
    start_dt, lesson = candidates[0]
    end = _parse_time(lesson.get("time_end")) or ""

    # "Starts in N min" hint for the widget's secondary line.
    delta_min = int((start_dt - now).total_seconds() // 60)
    if delta_min < 60:
        starts_in = f"через {delta_min} хв"
    elif delta_min < 60 * 24:
        hours = delta_min // 60
        mins = delta_min % 60
        starts_in = f"через {hours} год {mins} хв" if mins else f"через {hours} год"
    else:
        days = delta_min // (60 * 24)
        starts_in = f"через {days} дн"

    date_str = (lesson.get("date") or "").strip()
    return {
        "has_lesson": True,
        "next_lesson": {
            "subject": (lesson.get("subject") or "").strip() or "Пара",
            "date": date_str,
            "time_start": _parse_time(lesson.get("time_start")) or "",
            "time_end": end,
            "lesson_type": (lesson.get("lesson_type") or "").strip(),
            "room": (lesson.get("room") or "").strip(),
            "teacher": (lesson.get("teacher") or "").strip(),
            "starts_in": starts_in,
        },
    }


__all__ = ["build_widget_payload"]
