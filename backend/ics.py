"""RFC 5545 iCalendar helpers for the /api/v1/schedule.ics feed.

Extracted from main.py so the calendar formatting logic (escaping, VEVENT
assembly, Kyiv→UTC timestamp conversion) lives in one testable module
instead of being inlined in the route handler. The route stays in main.py;
it calls [build_vevent] per lesson and concatenates the lines.
"""

from __future__ import annotations

from datetime import datetime
from typing import Any

from tzutil import to_ics_utc


def escape_ics(value: str | None) -> str:
    """Escape a string for an iCalendar property value (RFC 5545 §3.3.11)."""
    if not value:
        return ""
    return (
        value.replace("\\", "\\\\")
        .replace(";", "\\;")
        .replace(",", "\\,")
        .replace("\n", "\\n")
        .replace("\r", "")
    )


def build_vevent(
    it: dict[str, Any], *, clean_group: str, stamp: str
) -> list[str]:
    """Build the VEVENT line block for one lesson dict.

    Returns an empty list if the lesson's date or start/end times can't be
    parsed (the route then simply skips it, matching the old ``continue``
    behaviour). Times are Kyiv wallclock in the DB; [to_ics_utc] localizes
    them to Europe/Kyiv before converting to UTC, so DST is correct.
    """
    d_raw = (it.get("date") or "").strip()
    ts = (it.get("time_start") or "").strip()
    te = (it.get("time_end") or "").strip()
    try:
        d_obj = datetime.strptime(d_raw, "%d.%m.%Y")
        sh, sm = map(int, ts.split(":"))
        eh, em = map(int, te.split(":"))
    except (ValueError, AttributeError):
        return []
    start = d_obj.replace(hour=sh, minute=sm)
    end = d_obj.replace(hour=eh, minute=em)

    subject = it.get("subject") or "Пара"
    ltype = (it.get("lesson_type") or "").strip()
    room = (it.get("room") or "").strip()
    teacher_name = (it.get("teacher") or "").strip()
    group_name = (it.get("group_name") or clean_group or "").strip()
    lnum = it.get("lesson_number")
    type_suffix = f" ({ltype})" if ltype else ""
    desc_parts = [
        p
        for p in [
            f"Викладач: {teacher_name}" if teacher_name else "",
            f"Аудиторія: {room}" if room else "",
            f"Група: {group_name}" if group_name else "",
        ]
        if p
    ]
    return [
        "BEGIN:VEVENT",
        f"UID:ukrduzt-{d_raw}-{lnum}-{group_name}@ukrduzt",
        f"DTSTAMP:{stamp}",
        f"DTSTART:{to_ics_utc(start)}",
        f"DTEND:{to_ics_utc(end)}",
        f"SUMMARY:{escape_ics(subject)}{type_suffix}",
        f"LOCATION:{escape_ics(room)}",
        f"DESCRIPTION:{escape_ics(' / '.join(desc_parts))}",
        "END:VEVENT",
    ]


__all__ = ["escape_ics", "build_vevent"]
