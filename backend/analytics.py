"""Usage analytics: who is following which group's schedule.

This module answers "how many students actually use the schedule, per group?"
without storing anything that identifies a person. It is the foundation of the
admin "Студенти" tab.

Design notes
------------
The ONLY reliable per-student signal is a UUID the client generates once and
sends as ``X-Device-Id``. IP addresses are useless for counting students:
- NAT / CGNAT merge a dorm's 200 phones into one public IP (count too low).
- Dynamic IPs give one student 10-20 IPs over a week (count too high).
- Raw IP is personal data under GDPR (ECJ Breyer v Germany).

So device_id is the primary key for "a student", and ip_hash (sha256 of IP +
per-deploy salt, never the raw IP) is kept only as a coarse geo / abuse signal.

Two tables (see database.py):
- ``api_usage``      — raw one-row-per-request log. Pruned to 30 days by the
                       nightly rollup so it stays bounded.
- ``daily_group_stats`` — pre-aggregated (date, group) → unique_devices /
                       request counts. The admin tab reads this, not the raw
                       log, so a year of history costs a few KB.

"Active 7d" = COUNT(DISTINCT device_id) in the last 7 calendar days. A student
who opened the app once on Monday is "active 7d" until next Monday — this
matches how analytics tools (GA, Mixpanel) define it, and is what an operator
means by "who's using it".
"""

from __future__ import annotations

import hashlib
import logging
import os
import secrets
from typing import Any

from database import get_connection

logger = logging.getLogger("ukrduzt-analytics")

# Endpoints whose hits count as "a student looked at a schedule". Anything else
# (/health, /ping, /docs, /api/v1/groups) is infrastructure, not usage, and is
# NOT logged — otherwise cron-job.org pings would inflate the numbers.
TRACKED_ENDPOINT_PREFIXES = (
    "/api/v1/schedule",      # the main app lookup
    "/api/v1/widget/",       # the home-screen widget (Android/iOS)
    "/api/v1/schedule.ics",  # calendar subscriptions (passive followers)
)

# How long to keep the raw log. The nightly rollup folds rows older than this
# into daily_group_stats, so this is the upper bound on the raw table size.
# 30 days × ~10k requests/day ≈ 4MB — fine for SQLite on Render free.
RAW_RETENTION_DAYS = 30

# Per-deploy salt for ip_hash. Generated once and persisted so the hash is
# stable across restarts (otherwise the same IP hashes differently after a
# redeploy and looks like a new "device"). Falls back to a random value if the
# file can't be written — analytics degrades to "ip_hash not comparable across
# restarts", which is acceptable.
_SALT_PATH = os.environ.get(
    "ANALYTICS_SALT_PATH", "data/analytics_salt"
)


def _load_or_create_salt() -> str:
    """Return a stable per-deploy salt for ip_hash, creating it on first call."""
    try:
        with open(_SALT_PATH, "r", encoding="utf-8") as fh:
            salt = fh.read().strip()
            if salt:
                return salt
    except OSError:
        pass  # first run, or no write access — generate below
    salt = secrets.token_hex(16)
    try:
        os.makedirs(os.path.dirname(_SALT_PATH) or ".", exist_ok=True)
        with open(_SALT_PATH, "w", encoding="utf-8") as fh:
            fh.write(salt)
    except OSError as exc:
        # Non-fatal: ip_hash just won't be stable across restarts. device_id
        # (the primary signal) is unaffected.
        logger.warning("could not persist analytics salt: %s", exc)
    return salt


_SALT = _load_or_create_salt()


def _is_tracked(path: str) -> bool:
    """True if a request path should be logged as a schedule lookup."""
    return any(path.startswith(p) for p in TRACKED_ENDPOINT_PREFIXES)


def _resolve_device_id(device_header: str | None, user_agent: str | None,
                       client_ip: str | None) -> tuple[str, bool]:
    """Pick the device_id for a request and report whether it's a real UUID.

    Returns (device_id, is_precise). When the client sent ``X-Device-Id`` we
    trust it (the Flutter app generates a UUID v4 on first launch and stores
    it in SharedPreferences). Otherwise we derive a fallback id from a hash of
    the User-Agent + IP — this over-merges NAT'd dorm traffic, so the caller
    marks it ``is_precise=False`` and the UI shows it as "≈ approximate".
    """
    if device_header:
        cleaned = device_header.strip()
        if cleaned:
            return cleaned, True
    # Fallback: hash what we have. This is deliberately a different signal from
    # ip_hash (it mixes UA so two phones on the same IP but different OS don't
    # collapse to one), but it's still imprecise behind shared NAT.
    material = f"{user_agent or ''}|{client_ip or ''}"
    return "fallback:" + hashlib.sha256(material.encode()).hexdigest()[:16], False


def _hash_ip(ip: str | None) -> str | None:
    """sha256(ip + per-deploy salt). Never store the raw IP."""
    if not ip:
        return None
    return hashlib.sha256(f"{ip}|{_SALT}".encode()).hexdigest()[:32]


def _extract_group(path: str, query_params: dict[str, str]) -> str | None:
    """Pull the group name out of a tracked request, or None if not group-scoped.

    - /api/v1/schedule?group=...     → query param
    - /api/v1/widget/{group}         → path segment
    - /api/v1/schedule.ics?group=... → query param (calendar subscription)
    """
    if path.startswith("/api/v1/widget/"):
        # /api/v1/widget/101-ЛЛГ-з26 → "101-ЛЛГ-з26"
        seg = path[len("/api/v1/widget/"):].split("?", 1)[0].strip("/")
        return seg or None
    g = (query_params.get("group") or "").strip()
    return g or None


def _classify_endpoint(path: str) -> str:
    """Bucket a tracked path into app / widget / ical for the rollup columns."""
    if path.startswith("/api/v1/widget/"):
        return "widget_requests"
    if path.startswith("/api/v1/schedule.ics"):
        return "ical_requests"
    return "app_requests"


def log_request(method: str, path: str, status: int,
                device_header: str | None, user_agent: str | None,
                client_ip: str | None, query_params: dict[str, str]) -> None:
    """Record one schedule lookup. Called from UsageAnalyticsMiddleware.

    Never raises: analytics is a best-effort signal, not a correctness
    requirement. A failed insert must not break a student's schedule request.
    """
    if not _is_tracked(path):
        return
    # OPTIONS preflight and HEAD keepalives aren't "a student looked"; skip.
    if method not in ("GET",):
        return
    device_id, _precise = _resolve_device_id(device_header, user_agent, client_ip)
    group = _extract_group(path, query_params)
    ip_hash = _hash_ip(client_ip)
    endpoint = _classify_endpoint(path)
    try:
        with get_connection() as conn:
            conn.execute(
                """
                INSERT INTO api_usage
                    (device_id, ip_hash, endpoint, group_name, status)
                VALUES (?, ?, ?, ?, ?)
                """,
                (device_id, ip_hash, endpoint, group, status),
            )
            conn.commit()
    except Exception as exc:  # pragma: no cover — defensive, must not break request
        logger.warning("analytics insert failed: %s", exc)


def rollup_daily() -> int:
    """Fold the raw api_usage log into daily_group_stats for yesterday's date
    (Kyiv time), then prune raw rows older than RAW_RETENTION_DAYS.

    Runs as a nightly background job (see main.lifespan) so the raw table stays
    bounded and the admin tab reads fast pre-aggregated rows. Returns the
    number of raw rows pruned.

    Why yesterday, not today: today is still accumulating, so rolling it up
    would freeze a partial count. Yesterday is complete.
    """
    from tzutil import kyiv_now

    yesterday = (kyiv_now() - __import__("datetime").timedelta(days=1)).date().isoformat()
    pruned = 0
    try:
        with get_connection() as conn:
            # Upsert the per-(date, group) rollup for yesterday.
            rows = conn.execute(
                """
                SELECT group_name, endpoint,
                       COUNT(*) AS total, COUNT(DISTINCT device_id) AS uniq
                FROM api_usage
                WHERE substr(ts, 1, 10) = ?
                  AND group_name IS NOT NULL
                GROUP BY group_name
                """,
                (yesterday,),
            ).fetchall()
            for r in rows:
                col = r["endpoint"]  # app_requests | widget_requests | ical_requests
                conn.execute(
                    f"""
                    INSERT INTO daily_group_stats
                        (date, group_name, unique_devices, total_requests,
                         app_requests, widget_requests, ical_requests)
                    VALUES (?, ?, ?, ?, 0, 0, 0)
                    ON CONFLICT(date, group_name) DO UPDATE SET
                        unique_devices = excluded.unique_devices,
                        total_requests = excluded.total_requests,
                        {col} = excluded.{col}
                    """,
                    (yesterday, r["group_name"], r["uniq"], r["total"]),
                )
            # Re-derive the per-endpoint split from the raw log so the upsert
            # above (which only set one of the three request columns) ends up
            # with all three correct. Cheaper than one query per group.
            split = conn.execute(
                """
                SELECT group_name, endpoint, COUNT(*) AS n
                FROM api_usage
                WHERE substr(ts, 1, 10) = ? AND group_name IS NOT NULL
                GROUP BY group_name, endpoint
                """,
                (yesterday,),
            ).fetchall()
            for s in split:
                conn.execute(
                    f"""
                    UPDATE daily_group_stats
                    SET {s["endpoint"]} = ?
                    WHERE date = ? AND group_name = ?
                    """,
                    (s["n"], yesterday, s["group_name"]),
                )
            # Prune raw rows older than the retention window.
            cur = conn.execute(
                """
                DELETE FROM api_usage
                WHERE ts < datetime('now', ?)
                """,
                (f"-{RAW_RETENTION_DAYS} days",),
            )
            pruned = cur.rowcount or 0
            conn.commit()
    except Exception as exc:  # pragma: no cover — defensive
        logger.warning("analytics rollup failed: %s", exc)
    return pruned


# ---------------------------------------------------------------------------
# Read-side queries for the admin "Студенти" tab
# ---------------------------------------------------------------------------

def overview(days: int = 7) -> dict[str, Any]:
    """Top-level numbers for the stat cards.

    - active_devices_{days}d: distinct device_ids hitting a tracked endpoint in
      the last N days. The headline "how many students use the app" number.
    - approx_note: True when most device_ids are fallback: hashes (no
      X-Device-Id from the client) — the UI then shows "≈" and a tooltip.
    - total_requests_{days}d: raw request volume (sanity check vs devices).
    - groups_active_{days}d: distinct groups touched in the window.
    """
    days = max(1, min(days, 90))
    with get_connection() as conn:
        row = conn.execute(
            f"""
            SELECT COUNT(DISTINCT device_id) AS devices,
                   COUNT(*) AS requests,
                   SUM(CASE WHEN device_id LIKE 'fallback:%' THEN 1 ELSE 0 END) AS fallback
            FROM api_usage
            WHERE ts >= datetime('now', ?)
            """,
            (f"-{days} days",),
        ).fetchone()
        groups = conn.execute(
            """
            SELECT COUNT(DISTINCT group_name) AS n
            FROM api_usage
            WHERE ts >= datetime('now', ?) AND group_name IS NOT NULL
            """,
            (f"-{days} days",),
        ).fetchone()
        devices = row["devices"] or 0
        fallback = row["fallback"] or 0
        return {
            f"active_devices_{days}d": devices,
            f"total_requests_{days}d": row["requests"] or 0,
            f"groups_active_{days}d": groups["n"] or 0,
            # If more than half the device ids are fallback hashes, the count
            # is approximate (NAT over-merge). Flag it so the UI says so.
            "approx_note": devices > 0 and fallback > devices / 2,
        }


def top_groups(limit: int = 20, days: int = 7) -> list[dict[str, Any]]:
    """Per-group table: active devices, total requests, last-seen, churn flag.

    churn=True when a group had activity 8-21 days ago but none in the last 7
    days — likely a renamed/graduated group worth investigating.
    """
    limit = max(1, min(limit, 100))
    days = max(1, min(days, 90))
    with get_connection() as conn:
        rows = conn.execute(
            """
            SELECT group_name,
                   COUNT(DISTINCT device_id) AS uniq,
                   COUNT(*) AS total,
                   MAX(ts) AS last_seen
            FROM api_usage
            WHERE ts >= datetime('now', ?) AND group_name IS NOT NULL
            GROUP BY group_name
            ORDER BY uniq DESC, total DESC
            LIMIT ?
            """,
            (f"-{days} days", limit),
        ).fetchall()
        # Churn check: was this group alive 8-21d ago?
        result = []
        for r in rows:
            churn_row = conn.execute(
                """
                SELECT 1 FROM api_usage
                WHERE group_name = ?
                  AND ts >= datetime('now', '-21 days')
                  AND ts <  datetime('now', '-7 days')
                LIMIT 1
                """,
                (r["group_name"],),
            ).fetchone()
            result.append({
                "group": r["group_name"],
                "active_devices": r["uniq"],
                "total_requests": r["total"],
                "last_seen": r["last_seen"],
                "churn": bool(churn_row),
            })
        return result


def hourly_heatmap(days: int = 14) -> list[dict[str, Any]]:
    """Requests bucketed by (day-of-week, hour) for the activity heatmap.

    Returns 7×24 = 168 rows {dow: 0-6 (Mon-Sun), hour: 0-23, count: N}. The
    heatmap reveals when students check the schedule (typically 7-9am before
    class and 22-23h at night) so the operator knows when NOT to run a sync.
    """
    days = max(1, min(days, 90))
    with get_connection() as conn:
        rows = conn.execute(
            """
            SELECT CAST(strftime('%w', ts) AS INTEGER) AS dow,
                   CAST(strftime('%H', ts) AS INTEGER) AS hour,
                   COUNT(*) AS cnt
            FROM api_usage
            WHERE ts >= datetime('now', ?)
            GROUP BY dow, hour
            """,
            (f"-{days} days",),
        ).fetchall()
        # SQLite %w is 0=Sunday..6=Saturday; normalise to 0=Mon..6=Sun so the
        # heatmap reads left-to-right Mon→Sun like a Ukrainian week.
        out = []
        for r in rows:
            dow = (r["dow"] - 1) % 7  # Sun(0)→6, Mon(1)→0, ..., Sat(6)→5
            out.append({"dow": dow, "hour": r["hour"], "count": r["cnt"]})
        return out


def trend(days: int = 30) -> list[dict[str, Any]]:
    """Daily active devices + total requests over the last N days.

    Reads daily_group_stats (the nightly rollup) for completed days and falls
    back to the raw api_usage for today. Returns one row per day, oldest first,
    so the line chart reads left-to-right as time advancing.
    """
    days = max(1, min(days, 365))
    with get_connection() as conn:
        rows = conn.execute(
            """
            SELECT date,
                   SUM(unique_devices) AS devices,
                   SUM(total_requests) AS requests
            FROM daily_group_stats
            WHERE date >= date('now', ?)
            GROUP BY date
            ORDER BY date ASC
            """,
            (f"-{days} days",),
        ).fetchall()
        result = [{"date": r["date"], "active_devices": r["devices"] or 0,
                   "total_requests": r["requests"] or 0} for r in rows]
        # Append today from the raw log (not yet rolled up).
        today = conn.execute(
            """
            SELECT COUNT(DISTINCT device_id) AS devices, COUNT(*) AS requests
            FROM api_usage
            WHERE substr(ts, 1, 10) = date('now')
            """
        ).fetchone()
        today_str = __import__("datetime").date.today().isoformat()
        if (today["devices"] or 0) > 0:
            result.append({"date": today_str,
                           "active_devices": today["devices"],
                           "total_requests": today["requests"]})
        return result
