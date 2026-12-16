"""Tests for usage analytics: middleware logging, read-side queries, the
nightly rollup, and the admin analytics endpoints (auth + shape).

What "ideal" means here:
- A student is counted by their X-Device-Id UUID, NOT by IP — two requests
  from the same UUID count as one student even if the IP changed (NAT/dynamic).
- /health, /ping, /docs, /api/v1/groups are NOT logged — only schedule lookups.
- Raw IP is never stored; only a salted hash.
- The middleware never breaks a request even if the DB is wedged.
- churn flag fires for a group silent 7+ days but alive 8-21 days ago.
- The rollup folds raw rows into daily_group_stats and prunes old ones.
- Analytics endpoints require admin auth (401 without, 200 with).
"""

from __future__ import annotations

from pathlib import Path

import pytest
from fastapi.testclient import TestClient

import analytics
import database
import main


# ---------------------------------------------------------------------------
# Fixtures — mirror test_admin.py's isolation pattern.
# ---------------------------------------------------------------------------

@pytest.fixture(autouse=True)
def _reset_sync_state(monkeypatch):
    """Stop the background sync + analytics loops so tests don't race."""
    main._sync_running.clear()
    main._initial_sync_done = False
    monkeypatch.setattr(main, "_start_sync", lambda force=False: False)
    yield
    main._sync_running.clear()


@pytest.fixture
def _isolated_db(tmp_path: Path, monkeypatch):
    db_path = tmp_path / "test_analytics.db"
    monkeypatch.setattr(database, "DB_PATH", db_path)
    monkeypatch.setattr(main, "init_db", database.init_db, raising=False)
    database.init_db()
    return db_path


@pytest.fixture
def _isolated_settings(tmp_path: Path, monkeypatch):
    settings_path = tmp_path / "admin_settings.json"
    monkeypatch.setattr(
        "settings.SETTINGS_PATH", settings_path, raising=False
    )
    # Isolate the analytics salt too so ip_hash is deterministic per test.
    monkeypatch.setattr(analytics, "_SALT", "test-salt-fixed")
    return settings_path


@pytest.fixture
def _client(_isolated_db, _isolated_settings):
    with TestClient(main.app) as c:
        yield c


def _login(client):
    r = client.post(
        "/api/v1/admin/login",
        json={"username": "admin", "password": "as12as"},
    )
    assert r.status_code == 200
    return r.json()["token"]


def _auth(token):
    return {"Authorization": f"Bearer {token}"}


# ---------------------------------------------------------------------------
# Middleware: what gets logged vs. ignored
# ---------------------------------------------------------------------------

def test_schedule_request_logged_with_device_id(_client):
    """A GET /api/v1/schedule with X-Device-Id is logged with that device id."""
    _client.get(
        "/api/v1/schedule?group=101-ЛЛГ-з26&date=15.12.2026",
        headers={"X-Device-Id": "uuid-student-1"},
    )
    with database.get_connection() as conn:
        row = conn.execute(
            "SELECT device_id, endpoint, group_name FROM api_usage "
            "WHERE device_id = ?", ("uuid-student-1",)
        ).fetchone()
    assert row is not None
    assert row["endpoint"] == "app_requests"
    assert row["group_name"] == "101-ЛЛГ-з26"


def test_widget_request_logged_with_group_from_path(_client):
    """A GET /api/v1/widget/{group} extracts the group from the path."""
    _client.get(
        "/api/v1/widget/202-ІПІ-з25",
        headers={"X-Device-Id": "uuid-student-2"},
    )
    with database.get_connection() as conn:
        row = conn.execute(
            "SELECT endpoint, group_name FROM api_usage "
            "WHERE device_id = ?", ("uuid-student-2",)
        ).fetchone()
    assert row is not None
    assert row["endpoint"] == "widget_requests"
    assert row["group_name"] == "202-ІПІ-з25"


def test_health_and_ping_not_logged(_client):
    """/health and /ping are infrastructure — must NOT inflate student counts."""
    before = _count_usage()
    _client.get("/health")
    _client.get("/ping")
    _client.get("/api/v1/groups")  # not a schedule lookup either
    _client.get("/api/v1/version")
    assert _count_usage() == before, "infrastructure endpoints were logged"


def test_head_and_options_not_logged(_client):
    """Only GET counts as 'a student looked' — HEAD keepalives are noise."""
    before = _count_usage()
    _client.head("/api/v1/schedule?group=X")
    assert _count_usage() == before


def test_fallback_device_id_when_no_header(_client):
    """Without X-Device-Id we fall back to a UA+IP hash, flagged 'fallback:'."""
    _client.get(
        "/api/v1/schedule?group=101-ЛЛГ-з26",
        headers={"User-Agent": "FlutterApp/1.0"},
    )
    with database.get_connection() as conn:
        row = conn.execute(
            "SELECT device_id FROM api_usage ORDER BY id DESC LIMIT 1"
        ).fetchone()
    assert row["device_id"].startswith("fallback:")


def test_same_uuid_counts_as_one_device(_client):
    """Two requests from one UUID = one student, regardless of IP."""
    _client.get("/api/v1/schedule?group=101-ЛЛГ-з26",
                headers={"X-Device-Id": "uuid-x", "X-Forwarded-For": "1.1.1.1"})
    _client.get("/api/v1/schedule?group=101-ЛЛГ-з26",
                headers={"X-Device-Id": "uuid-x", "X-Forwarded-For": "2.2.2.2"})
    with database.get_connection() as conn:
        uniq = conn.execute(
            "SELECT COUNT(DISTINCT device_id) FROM api_usage WHERE device_id='uuid-x'"
        ).fetchone()[0]
    assert uniq == 1


def test_raw_ip_never_stored(_client):
    """ip_hash is sha256(ip+salt); the raw IP must never appear in the table."""
    _client.get(
        "/api/v1/schedule?group=101-ЛЛГ-з26",
        headers={"X-Device-Id": "uuid-ip", "X-Forwarded-For": "203.0.113.42"},
    )
    with database.get_connection() as conn:
        row = conn.execute(
            "SELECT ip_hash FROM api_usage WHERE device_id='uuid-ip'"
        ).fetchone()
    assert row["ip_hash"] is not None
    assert "203.0.113.42" not in row["ip_hash"]
    assert len(row["ip_hash"]) == 32  # truncated sha256 hex


def test_middleware_never_breaks_request(_client, monkeypatch):
    """A DB error inside log_request must not turn a 200 into a 500."""
    def boom(*a, **kw):
        raise RuntimeError("simulated DB outage")
    monkeypatch.setattr(analytics, "log_request", boom)
    r = _client.get("/api/v1/schedule?group=101-ЛЛГ-з26",
                    headers={"X-Device-Id": "uuid-x"})
    # The handler returns 404 (no lessons) — but NOT 500 from the middleware.
    assert r.status_code in (200, 404, 503)


# ---------------------------------------------------------------------------
# Read-side queries
# ---------------------------------------------------------------------------

def _seed_three_devices(_client):
    for dev, grp in [("uuid-a", "101-ЛЛГ-з26"), ("uuid-b", "101-ЛЛГ-з26"),
                     ("uuid-c", "202-ІПІ-з25")]:
        _client.get(f"/api/v1/schedule?group={grp}",
                    headers={"X-Device-Id": dev})


def test_overview_counts_distinct_devices(_client):
    _seed_three_devices(_client)
    ov = analytics.overview(days=7)
    assert ov["active_devices_7d"] == 3
    assert ov["groups_active_7d"] == 2
    assert ov["total_requests_7d"] == 3
    assert ov["approx_note"] is False  # all are real UUIDs


def test_overview_approx_flag_when_mostly_fallback(_client):
    _client.get("/api/v1/schedule?group=X")  # no X-Device-Id → fallback
    _client.get("/api/v1/schedule?group=X")  # another fallback (different UA→IP)
    ov = analytics.overview(days=7)
    assert ov["approx_note"] is True


def test_top_groups_sorted_by_active_devices(_client):
    _seed_three_devices(_client)
    # group 101 has 2 devices, group 202 has 1
    groups = analytics.top_groups(limit=10, days=7)
    assert len(groups) == 2
    assert groups[0]["group"] == "101-ЛЛГ-з26"
    assert groups[0]["active_devices"] == 2
    assert groups[1]["active_devices"] == 1


def test_churn_detected(_client):
    """A group alive 10 days ago but silent 7 days → churn=True."""
    with database.get_connection() as conn:
        conn.execute(
            "INSERT INTO api_usage (ts, device_id, endpoint, group_name, status) "
            "VALUES (datetime('now','-10 days'), 'old-uuid', 'app_requests', '301-ФІТ-з24', 200)"
        )
        conn.commit()
    groups = analytics.top_groups(limit=50, days=7)
    # 301-ФІТ-з24 has NO activity in last 7 days, so it won't appear in the
    # 7-day top_groups. Verify churn via a direct check instead: query with
    # days=30 so it's included, then assert churn.
    groups30 = analytics.top_groups(limit=50, days=30)
    churned = [g for g in groups30 if g["group"] == "301-ФІТ-з24"]
    assert churned, "churn group should appear in 30d window"
    assert churned[0]["churn"] is True


def test_hourly_heatmap_returns_dow_hour_cells(_client):
    _client.get("/api/v1/schedule?group=101-ЛЛГ-з26",
                headers={"X-Device-Id": "uuid-h"})
    cells = analytics.hourly_heatmap(days=14)
    assert len(cells) >= 1
    assert all(0 <= c["dow"] <= 6 for c in cells)
    assert all(0 <= c["hour"] <= 23 for c in cells)
    assert all(c["count"] >= 1 for c in cells)


def test_trend_includes_today(_client):
    """trend() reads daily_group_stats for past days + raw log for today."""
    _client.get("/api/v1/schedule?group=101-ЛЛГ-з26",
                headers={"X-Device-Id": "uuid-t"})
    pts = analytics.trend(days=30)
    assert len(pts) >= 1
    today = pts[-1]
    assert today["active_devices"] >= 1


# ---------------------------------------------------------------------------
# Nightly rollup
# ---------------------------------------------------------------------------

def test_rollup_prunes_old_rows(_client):
    """rollup_daily deletes raw rows older than 30 days."""
    with database.get_connection() as conn:
        conn.execute(
            "INSERT INTO api_usage (ts, device_id, endpoint, group_name, status) "
            "VALUES (datetime('now','-40 days'), 'ancient', 'app_requests', 'G', 200)"
        )
        conn.commit()
    pruned = analytics.rollup_daily()
    assert pruned >= 1
    with database.get_connection() as conn:
        remaining = conn.execute(
            "SELECT COUNT(*) FROM api_usage WHERE device_id='ancient'"
        ).fetchone()[0]
    assert remaining == 0


# ---------------------------------------------------------------------------
# Admin endpoints (auth + shape)
# ---------------------------------------------------------------------------

def test_analytics_endpoints_require_auth(_client):
    for ep in ["/analytics/overview", "/analytics/groups",
               "/analytics/heatmap", "/analytics/trends"]:
        r = _client.get(f"/api/v1/admin{ep}")
        assert r.status_code == 401, f"{ep} should require auth"


def test_analytics_overview_endpoint(_client):
    _seed_three_devices(_client)
    token = _login(_client)
    r = _client.get("/api/v1/admin/analytics/overview?days=7",
                    headers=_auth(token))
    assert r.status_code == 200
    body = r.json()
    assert body["active_devices_7d"] == 3
    assert body["groups_active_7d"] == 2


def test_analytics_groups_endpoint(_client):
    _seed_three_devices(_client)
    token = _login(_client)
    r = _client.get("/api/v1/admin/analytics/groups?days=7&limit=10",
                    headers=_auth(token))
    assert r.status_code == 200
    body = r.json()
    assert body["days"] == 7
    assert len(body["groups"]) == 2
    assert body["groups"][0]["group"] == "101-ЛЛГ-з26"


def test_analytics_heatmap_endpoint(_client):
    _client.get("/api/v1/schedule?group=101-ЛЛГ-з26",
                headers={"X-Device-Id": "uuid-h"})
    token = _login(_client)
    r = _client.get("/api/v1/admin/analytics/heatmap?days=14",
                    headers=_auth(token))
    assert r.status_code == 200
    body = r.json()
    assert body["days"] == 14
    assert isinstance(body["cells"], list)


def test_analytics_trends_endpoint(_client):
    _client.get("/api/v1/schedule?group=101-ЛЛГ-з26",
                headers={"X-Device-Id": "uuid-t"})
    token = _login(_client)
    r = _client.get("/api/v1/admin/analytics/trends?days=30",
                    headers=_auth(token))
    assert r.status_code == 200
    body = r.json()
    assert body["days"] == 30
    assert isinstance(body["points"], list)


def test_analytics_students_tab_in_html(_client):
    """The admin shell must advertise the Students tab so an operator can find it."""
    body = _client.get("/admin").text
    assert 'data-tab="students"' in body
    assert "👥 Студенти" in body


# ---------------------------------------------------------------------------
# Migration v3
# ---------------------------------------------------------------------------

def test_migration_v3_creates_tables(tmp_path, monkeypatch):
    """A fresh DB lands at user_version=3 with both analytics tables present."""
    monkeypatch.setattr(database, "DB_PATH", tmp_path / "fresh.db")
    database.init_db()
    with database.get_connection() as conn:
        v = conn.execute("PRAGMA user_version").fetchone()[0]
        tables = {r[0] for r in conn.execute(
            "SELECT name FROM sqlite_master WHERE type='table'"
        ).fetchall()}
    assert v == 3
    assert "api_usage" in tables
    assert "daily_group_stats" in tables


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

def _count_usage() -> int:
    with database.get_connection() as conn:
        return conn.execute("SELECT COUNT(*) FROM api_usage").fetchone()[0]
