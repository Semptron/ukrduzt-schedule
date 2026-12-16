"""Tests for the public landing page at GET /.

Covers:
- Content negotiation: browsers (Accept: text/html) get HTML, everything else
  gets JSON. curl with no Accept header gets JSON.
- The JSON descriptor is enriched: stats, sync state, server_time, smart
  status, endpoint list with descriptions.
- Smart status: ok / degraded / error / booting based on sync freshness.
- No admin link leaks into either representation (the panel is reached only by
  people who know its URL).
- HEAD works (keepalive).
- Cache-Control is set so bot pings don't recompute the aggregate every time.
- _last_sync_at is stamped on both sync success and sync failure.
"""

from __future__ import annotations

from collections.abc import Iterator
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

import main
import root_page


@pytest.fixture(autouse=True)
def _reset_sync_state(monkeypatch) -> Iterator[None]:
    main._sync_running.clear()
    main._initial_sync_done = False
    main._last_sync_stats = None
    main._last_sync_error = None
    main._last_sync_at = None
    monkeypatch.setattr(main, "SYNC_INTERVAL_SECONDS", 10_000)
    monkeypatch.setattr(main, "_start_sync", lambda force=False: False)
    yield
    main._sync_running.clear()


@pytest.fixture
def _isolated_db(tmp_path: Path, monkeypatch):
    import database
    db_path = tmp_path / "test_root.db"
    monkeypatch.setattr(database, "DB_PATH", db_path)
    monkeypatch.setattr(main, "init_db", database.init_db, raising=False)
    database.init_db()
    return db_path


@pytest.fixture
def _client(_isolated_db):
    with TestClient(main.app) as c:
        yield c


# ---------------------------------------------------------------------------
# Content negotiation
# ---------------------------------------------------------------------------

def test_default_accept_returns_json(_client):
    """curl with no Accept header gets JSON, not HTML."""
    r = _client.get("/")
    assert r.status_code == 200
    assert "application/json" in r.headers["content-type"]
    body = r.json()
    assert body["service"] == "ukrduzt-schedule"


def test_browser_accept_returns_html(_client):
    """A browser Accept: text/html gets the landing page."""
    r = _client.get("/", headers={"Accept": "text/html,application/xhtml+xml"})
    assert r.status_code == 200
    assert "text/html" in r.headers["content-type"]
    assert "<!DOCTYPE html>" in r.text
    assert "UkrDUZT Schedule" in r.text


def test_json_accept_returns_json(_client):
    """Explicit application/json is respected over text/html."""
    r = _client.get("/", headers={"Accept": "application/json"})
    assert "application/json" in r.headers["content-type"]
    assert r.json()["service"] == "ukrduzt-schedule"


def test_head_works(_client):
    """HEAD / is a valid keepalive (returns headers, no body)."""
    r = _client.head("/")
    assert r.status_code == 200
    assert r.content == b""


# ---------------------------------------------------------------------------
# JSON shape
# ---------------------------------------------------------------------------

def test_json_has_smart_status_and_stats(_client):
    body = _client.get("/").json()
    assert "status" in body  # ok | degraded | error | booting
    assert "status_label" in body
    assert "server_time" in body
    assert "last_sync_ago" in body
    assert "stats" in body
    for key in ("lessons", "groups", "teachers", "with_room", "teacher_coverage"):
        assert key in body["stats"]
    assert "sync" in body
    for key in ("in_progress", "interval_seconds", "last_at", "last_error", "last_stats"):
        assert key in body["sync"]


def test_json_endpoints_have_descriptions(_client):
    """Each endpoint is an object with method/path/desc, not a bare string."""
    body = _client.get("/").json()
    assert isinstance(body["endpoints"], list)
    assert len(body["endpoints"]) >= 8
    e = body["endpoints"][0]
    assert {"method", "path", "desc"} <= set(e.keys())


def test_json_lists_ical_and_widget(_client):
    """The public-facing iCal and widget endpoints are advertised."""
    paths = {e["path"] for e in _client.get("/").json()["endpoints"]}
    assert "/api/v1/schedule.ics" in paths
    assert "/api/v1/widget/{group}" in paths


def test_cache_control_set(_client):
    """Both representations set Cache-Control so bot pings don't recompute."""
    j = _client.get("/")
    h = _client.get("/", headers={"Accept": "text/html"})
    assert "max-age=60" in j.headers.get("cache-control", "")
    assert "max-age=60" in h.headers.get("cache-control", "")


# ---------------------------------------------------------------------------
# No admin link (key requirement)
# ---------------------------------------------------------------------------

def test_json_has_no_admin_link(_client):
    """The public descriptor must not advertise /admin."""
    body = _client.get("/").json()
    body_str = str(body)
    assert "/admin" not in body_str
    assert "admin" not in {k.lower() for k in body.keys()}


def test_html_has_no_admin_link(_client):
    """The landing page must not link to /admin."""
    html = _client.get("/", headers={"Accept": "text/html"}).text
    assert 'href="/admin"' not in html
    assert "/admin" not in html


# ---------------------------------------------------------------------------
# Smart status
# ---------------------------------------------------------------------------

def test_status_booting_before_first_sync(_client):
    """No sync has run yet → status is 'booting' (distinct from error)."""
    assert _client.get("/").json()["status"] == "booting"


def test_status_ok_after_fresh_sync(_client, monkeypatch):
    main._last_sync_at = main._kyiv_now_iso()
    main._last_sync_error = None
    assert _client.get("/").json()["status"] == "ok"


def test_status_error_when_sync_failed(_client):
    main._last_sync_at = main._kyiv_now_iso()
    main._last_sync_error = "connection refused"
    assert _client.get("/").json()["status"] == "error"


def test_status_degraded_when_sync_stale(_client, monkeypatch):
    """A sync > 2× interval ago → 'degraded' (data stale, API up)."""
    from datetime import timedelta
    from tzutil import kyiv_now
    main._last_sync_at = (kyiv_now() - timedelta(seconds=30_000)).isoformat(timespec="seconds")
    main._last_sync_error = None
    monkeypatch.setattr(main, "SYNC_INTERVAL_SECONDS", 10_000)
    assert _client.get("/").json()["status"] == "degraded"


def test_status_label_human_readable(_client):
    body = _client.get("/").json()
    assert body["status_label"] in ("працює", "дані несвіжі", "помилка sync", "запуск")


def test_last_sync_ago_humanized(_client, monkeypatch):
    """The age is shown as 'щойно'/'N хв тому', not a raw second count."""
    main._last_sync_at = main._kyiv_now_iso()
    main._last_sync_error = None
    ago = _client.get("/").json()["last_sync_ago"]
    assert ago == "щойно"  # just synced → "щойно"


# ---------------------------------------------------------------------------
# _last_sync_at stamped by _execute_sync_safe
# ---------------------------------------------------------------------------

def test_last_sync_at_set_on_success(monkeypatch, tmp_path):
    """A successful sync stamps _last_sync_at."""
    import database
    monkeypatch.setattr(database, "DB_PATH", tmp_path / "s.db")
    monkeypatch.setattr(main, "init_db", database.init_db, raising=False)
    database.init_db()
    main._last_sync_at = None
    monkeypatch.setattr(main, "run_sync", lambda force=False: {"found_files": 0})
    main._execute_sync_safe(force=False)
    assert main._last_sync_at is not None


def test_last_sync_at_set_on_failure(monkeypatch, tmp_path):
    """A failed sync ALSO stamps _last_sync_at (so staleness is detectable)."""
    import database
    monkeypatch.setattr(database, "DB_PATH", tmp_path / "f.db")
    monkeypatch.setattr(main, "init_db", database.init_db, raising=False)
    database.init_db()
    main._last_sync_at = None

    def boom(force=False):
        raise RuntimeError("network down")
    monkeypatch.setattr(main, "run_sync", boom)
    main._execute_sync_safe(force=False)
    assert main._last_sync_at is not None
    assert main._last_sync_error == "network down"


# ---------------------------------------------------------------------------
# HTML page content
# ---------------------------------------------------------------------------

def test_html_has_live_stats_and_badge(_client, monkeypatch):
    main._last_sync_at = main._kyiv_now_iso()
    main._last_sync_error = None
    html = _client.get("/", headers={"Accept": "text/html"}).text
    assert "UkrDUZT Schedule" in html
    assert "працює" in html  # status label in badge
    # The CTA buttons link to public resources only.
    assert "/api/v1/schedule.ics" in html
    assert "/docs" in html


def test_html_is_responsive(_client):
    """The page has the viewport meta tag so it scales on phones."""
    html = _client.get("/", headers={"Accept": "text/html"}).text
    assert 'name="viewport"' in html
    assert "width=device-width" in html


def test_html_has_no_external_deps(_client):
    """No external scripts/fonts — self-contained, works if a CDN is down."""
    html = _client.get("/", headers={"Accept": "text/html"}).text
    assert "<script" not in html  # no JS at all
    assert "https://" not in html.split("<style>")[1].split("</style>")[0]


# ---------------------------------------------------------------------------
# root_page.compute_status unit tests (no client needed)
# ---------------------------------------------------------------------------

def test_compute_status_booting():
    r = root_page.compute_status(None, None, None, "2026-12-15T12:00:00+02:00")
    assert r["status"] == "booting"


def test_compute_status_error_overrides_staleness():
    """Even if data is fresh, an error wins (operator must see it)."""
    now = "2026-12-15T12:00:00+02:00"
    r = root_page.compute_status("boom", now, 3600, now)
    assert r["status"] == "error"


def test_compute_status_degraded():
    from datetime import timedelta
    from tzutil import kyiv_now
    now = kyiv_now()
    old = (now - timedelta(seconds=10_000)).isoformat(timespec="seconds")
    r = root_page.compute_status(None, old, 3600, now.isoformat(timespec="seconds"))
    assert r["status"] == "degraded"


def test_compute_status_ok():
    now = "2026-12-15T12:00:00+02:00"
    r = root_page.compute_status(None, now, 3600, now)
    assert r["status"] == "ok"


def test_humanize_age_buckets():
    assert root_page._humanize_age(None) == "невідомо"
    assert root_page._humanize_age(10) == "щойно"
    assert root_page._humanize_age(120).endswith("хв тому")
    assert root_page._humanize_age(7200).endswith("год тому")
    assert root_page._humanize_age(200000).endswith("дн тому")
