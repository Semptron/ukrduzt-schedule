"""Centralized Europe/Kyiv timezone helpers.

Lesson times in the database are Kyiv wallclock stored as naive strings
(e.g. ``"09:00"``, ``"24.11.2026"``). To compare them with "now" or emit
UTC iCalendar timestamps correctly we must treat them as ``Europe/Kyiv``,
which observes EU DST rules: **UTC+2 (EET) in winter, UTC+3 (EEST) in
summer** (clocks forward the last Sunday of March, back the last Sunday
of October). A hardcoded ``timedelta(hours=2)`` offset is therefore wrong
by one hour for roughly seven months of the year, which shifts the
home-screen widget's "next lesson" selection and every iCalendar event.

These helpers use the IANA tz database via ``zoneinfo`` (Python 3.9+),
so DST is applied automatically. The Docker image installs ``tzdata``
(see backend/Dockerfile) and ``tzdata`` is also listed in
requirements.txt as a fallback for hosts without system zoneinfo.
"""

from __future__ import annotations

from datetime import date, datetime, timezone

try:  # Python 3.9+
    from zoneinfo import ZoneInfo
except ImportError:  # pragma: no cover - unsupported runtime
    ZoneInfo = None  # type: ignore[assignment]

# Europe/Kyiv: EET (UTC+2) winter / EEST (UTC+3) summer. Falls back to UTC
# only on a pre-3.9 interpreter without zoneinfo, which the image never is.
KYIV = ZoneInfo("Europe/Kyiv") if ZoneInfo is not None else timezone.utc


def kyiv_now() -> datetime:
    """Return the current moment as an aware Europe/Kyiv datetime."""
    return datetime.now(KYIV)


def kyiv_today() -> date:
    """Return today's date in Kyiv (independent of the server's TZ env)."""
    return kyiv_now().date()


def to_aware_kyiv(dt_naive: datetime) -> datetime:
    """Attach Europe/Kyiv to a naive Kyiv wallclock datetime.

    ``dt_naive`` is a wallclock instant (e.g. built via
    ``datetime.combine(date, time)``). Attaching ``KYIV`` and later
    converting with ``astimezone`` resolves the correct DST offset for
    that wallclock, not a fixed +2h.
    """
    return dt_naive.replace(tzinfo=KYIV)


def kyiv_from_server_now(server_now: datetime | None) -> datetime:
    """Convert an injected "now" to an aware Europe/Kyiv datetime.

    ``server_now`` is the test seam used by the widget builder: tests pass
    a naive datetime meaning UTC, the runtime passes ``None`` for the real
    Kyiv now. Naive input is treated as UTC and then converted so DST is
    applied correctly regardless of the server clock or ``TZ`` env.
    """
    if server_now is None:
        return kyiv_now()
    if server_now.tzinfo is None:
        server_now = server_now.replace(tzinfo=timezone.utc)
    return server_now.astimezone(KYIV)


def to_ics_utc(dt_naive_kyiv: datetime) -> str:
    """Format a naive Kyiv-local datetime as a UTC iCalendar timestamp (``Z``).

    We emit ``...Z`` (UTC) rather than a ``VTIMEZONE`` block — simpler,
    universally supported by calendar clients, and correct in every
    timezone. Localizing to Europe/Kyiv before converting to UTC applies
    the right DST offset (UTC+2 winter / UTC+3 summer) instead of a
    fixed ``-2h``.
    """
    return to_aware_kyiv(dt_naive_kyiv).astimezone(timezone.utc).strftime(
        "%Y%m%dT%H%M%SZ"
    )


__all__ = [
    "KYIV",
    "kyiv_now",
    "kyiv_today",
    "to_aware_kyiv",
    "kyiv_from_server_now",
    "to_ics_utc",
]
