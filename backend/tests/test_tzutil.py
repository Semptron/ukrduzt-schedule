"""Regression tests for the centralized Europe/Kyiv timezone helpers.

These lock in DST handling: Kyiv is UTC+2 (EET) in winter and UTC+3 (EEST)
in summer. A previous implementation hardcoded ``timedelta(hours=2)``, which
was wrong by one hour for ~7 months of the year — shifting every iCalendar
event and the widget's "next lesson" selection. These tests prove the
``zoneinfo``-based helpers apply the correct offset per wallclock date.
"""

from datetime import datetime, timezone

from tzutil import KYIV, kyiv_from_server_now, kyiv_now, kyiv_today, to_ics_utc


def test_to_ics_utc_winter_eet_minus_two():
    # 24 Nov 2026 = standard time (EET, UTC+2). Kyiv 09:00 -> 07:00 UTC.
    assert to_ics_utc(datetime(2026, 11, 24, 9, 0)) == "20261124T070000Z"


def test_to_ics_utc_summer_eest_minus_three():
    # 15 Jul 2026 = DST (EEST, UTC+3). Kyiv 09:00 -> 06:00 UTC.
    # The old hardcoded -2h would have produced 070000Z (wrong by 1h).
    assert to_ics_utc(datetime(2026, 7, 15, 9, 0)) == "20260715T060000Z"


def test_to_ics_utc_around_dst_spring_forward():
    # DST starts 2026-03-29 03:00 EET -> 04:00 EEST (last Sunday of March).
    # Just before: 02:30 EET = 00:30 UTC. Just after: 02:30 wallclock does
    # not exist, but 03:30 EEST = 00:30 UTC — same instant. We assert the
    # wallclock 02:30 on 29.03 maps to 00:30 UTC (EET, pre-transition).
    assert to_ics_utc(datetime(2026, 3, 29, 2, 30)) == "20260329T003000Z"
    # 05:00 on 29.03 is post-transition (EEST, UTC+3): -> 02:00 UTC.
    assert to_ics_utc(datetime(2026, 3, 29, 5, 0)) == "20260329T020000Z"


def test_kyiv_from_server_now_naive_utc_is_summer_plus_three():
    # Naive server_now is treated as UTC. 2026-07-15 08:00 UTC -> 11:00 Kyiv
    # (EEST, +3). The old +2 would have returned 10:00.
    now_kyiv = kyiv_from_server_now(datetime(2026, 7, 15, 8, 0))
    assert now_kyiv.tzinfo is KYIV
    assert now_kyiv.hour == 11


def test_kyiv_from_server_now_naive_utc_is_winter_plus_two():
    # 2026-11-29 08:00 UTC -> 10:00 Kyiv (EET, +2).
    now_kyiv = kyiv_from_server_now(datetime(2026, 11, 29, 8, 0))
    assert now_kyiv.hour == 10


def test_kyiv_from_server_now_aware_is_converted_not_reinterpreted():
    # An aware UTC datetime must be converted to Kyiv, not reinterpreted.
    aware_utc = datetime(2026, 7, 15, 8, 0, tzinfo=timezone.utc)
    assert kyiv_from_server_now(aware_utc).hour == 11


def test_kyiv_now_returns_aware_kyiv():
    now = kyiv_now()
    assert now.tzinfo is KYIV


def test_kyiv_today_is_a_date():
    assert kyiv_today().isoformat().count("-") == 2
