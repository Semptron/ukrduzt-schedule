"""Tests for the admin panel: auth, settings CRUD, sync trigger, uploads,
backup status, lessons/changes browsing, and the HTML shell.

Auth model under test:
- POST /api/v1/admin/login with admin/as12as returns a Bearer token + cookie.
- Every protected route 401s without the token, 200s with it.
- Wrong credentials 401; brute-force is throttled (10/min).

Settings model under test:
- GET returns the effective settings + restart_required list.
- PUT merges a partial, persists to data/admin_settings.json, applies the
  runtime-mutable keys live (sync interval, token, upload limit, bells,
  portal URL, workers), and reports which keys need a restart.

The tests use an isolated DB + isolated settings file (tmp_path) so they
don't clobber the developer's data/ or each other.
"""

from __future__ import annotations

import json
from collections.abc import Iterator
from pathlib import Path

import pytest
from fastapi.testclient import TestClient

import admin as admin_module
import auth
import database
import main
import settings as settings_mod


# ---------------------------------------------------------------------------
# Fixtures
# ---------------------------------------------------------------------------

@pytest.fixture(autouse=True)
def _reset_sync_state(monkeypatch) -> Iterator[None]:
    """Same reset as test_main: stop the background sync loop, clear flags, and
    make run_sync a fast no-op so admin sync-trigger tests don't hit network."""
    main._sync_running.clear()
    main._initial_sync_done = False
    main._last_sync_stats = None
    main._last_sync_error = None
    monkeypatch.setattr(
        main,
        "run_sync",
        lambda force=False: {
            "found_files": 0, "updated_files": 0,
            "failed_files": 0, "parsed_lessons": 0,
        },
    )
    monkeypatch.setattr(main, "SYNC_INTERVAL_SECONDS", 10_000)
    monkeypatch.setattr(main, "_start_sync", lambda force=False: False)
    yield
    main._sync_running.clear()


@pytest.fixture
def _isolated_db(tmp_path: Path, monkeypatch) -> Path:
    db_path = tmp_path / "test_admin.db"
    monkeypatch.setattr(database, "DB_PATH", db_path)
    monkeypatch.setattr(main, "init_db", database.init_db, raising=False)
    database.init_db()
    return db_path


@pytest.fixture
def _isolated_settings(tmp_path: Path, monkeypatch) -> Path:
    """Point settings at a throwaway JSON file + reset the auth secret so tests
    don't share state with each other or with a real dev file."""
    settings_path = tmp_path / "admin_settings.json"
    monkeypatch.setattr(settings_mod, "SETTINGS_PATH", settings_path)
    secret_path = tmp_path / "admin_secret"
    monkeypatch.setattr(auth, "_SECRET_PATH", secret_path)
    # Force the secret to be re-read from the new path.
    monkeypatch.setattr(auth, "_secret_value", None)
    return settings_path


@pytest.fixture
def _client(_isolated_db, _isolated_settings):
    """A TestClient with isolated DB + settings. Auth env (admin/as12as) is the
    module default, so no monkeypatch needed."""
    main.limiter._storage.reset()
    with TestClient(main.app) as c:
        yield c


def _login(client, username="admin", password="as12as"):
    r = client.post("/api/v1/admin/login", json={"username": username, "password": password})
    assert r.status_code == 200, r.text
    return r.json()["token"]


def _auth_headers(token):
    return {"Authorization": f"Bearer {token}"}


# ---------------------------------------------------------------------------
# HTML shell
# ---------------------------------------------------------------------------

def test_admin_html_served(_client):
    r = _client.get("/admin")
    assert r.status_code == 200
    assert "text/html" in r.headers["content-type"]
    # The shell must contain the brand and the login form so a human landing
    # on /admin sees something useful immediately.
    body = r.text
    assert "Адмін-панель" in body
    assert 'id="loginForm"' in body


def test_admin_html_trailing_slash(_client):
    r = _client.get("/admin/")
    assert r.status_code == 200


# ---------------------------------------------------------------------------
# Login / session
# ---------------------------------------------------------------------------

def test_login_success_returns_token_and_cookie(_client):
    r = _client.post("/api/v1/admin/login", json={"username": "admin", "password": "as12as"})
    assert r.status_code == 200
    body = r.json()
    assert "token" in body and body["token"]
    assert body["username"] == "admin"
    assert body["expires_in"] > 0
    # The cookie is HttpOnly + SameSite=Strict so a browser carries it without
    # JS touching it (CSRF defense). `secure` is only set over HTTPS (TestClient
    # is HTTP, so we don't assert it here — see test_login_sets_secure_over_https).
    cookie = r.headers.get("set-cookie", "")
    assert "admin_session=" in cookie
    assert "HttpOnly" in cookie
    assert "SameSite=strict" in cookie


def test_login_sets_secure_over_https(_client):
    """When the request arrives over HTTPS (or behind a TLS-terminating proxy
    that sets X-Forwarded-Proto), the cookie must carry `secure` so a browser
    never leaks it over plain HTTP."""
    r = _client.post(
        "/api/v1/admin/login",
        json={"username": "admin", "password": "as12as"},
        headers={"X-Forwarded-Proto": "https"},
    )
    assert r.status_code == 200
    cookie = r.headers.get("set-cookie", "")
    assert "Secure" in cookie


def test_login_wrong_password_401(_client):
    r = _client.post("/api/v1/admin/login", json={"username": "admin", "password": "wrong"})
    assert r.status_code == 401
    # Don't leak which field was wrong.
    assert "логін або пароль" in r.json()["detail"].lower()


def test_login_wrong_username_401(_client):
    r = _client.post("/api/v1/admin/login", json={"username": "root", "password": "as12as"})
    assert r.status_code == 401


def test_login_empty_body_401(_client):
    r = _client.post("/api/v1/admin/login", json={})
    assert r.status_code == 401


def test_protected_route_401_without_token(_client):
    r = _client.get("/api/v1/admin/settings")
    assert r.status_code == 401


def test_protected_route_401_with_bad_token(_client):
    r = _client.get("/api/v1/admin/settings", headers=_auth_headers("garbage.token"))
    assert r.status_code == 401


def test_session_endpoint_returns_remaining(_client):
    token = _login(_client)
    r = _client.get("/api/v1/admin/session", headers=_auth_headers(token))
    assert r.status_code == 200
    assert r.json()["username"] == "admin"
    assert r.json()["expires_in"] > 0


def test_logout_clears_cookie(_client):
    token = _login(_client)
    r = _client.post("/api/v1/admin/logout", headers=_auth_headers(token))
    assert r.status_code == 200
    assert "admin_session=" in r.headers.get("set-cookie", "")
    # The token itself is stateless, so it's still technically valid until it
    # expires; logout is client-side (drop the token). The server clears the
    # cookie so a browser session ends cleanly.


def test_login_rate_limited(_client):
    """10/min on /login: the 11th attempt in a minute is 429."""
    main.limiter._storage.reset()
    codes = []
    for _ in range(11):
        r = _client.post("/api/v1/admin/login", json={"username": "admin", "password": "x"})
        codes.append(r.status_code)
    # First 10 are 401 (wrong password), 11th is 429 (throttled).
    assert codes[:10] == [401] * 10
    assert codes[10] == 429


def test_cookie_alone_authenticates(_client):
    """A request with only the admin_session cookie (no Authorization header)
    must authenticate — the browser uses this path."""
    r = _client.post("/api/v1/admin/login", json={"username": "admin", "password": "as12as"})
    token = r.json()["token"]
    # TestClient persists cookies across calls on the same client.
    r2 = _client.get("/api/v1/admin/session")
    assert r2.status_code == 200
    assert r2.json()["username"] == "admin"


# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

def test_get_settings_returns_defaults(_client):
    token = _login(_client)
    r = _client.get("/api/v1/admin/settings", headers=_auth_headers(token))
    assert r.status_code == 200
    body = r.json()
    assert "settings" in body
    assert "restart_required" in body
    s = body["settings"]
    # Defaults captured from env at import time.
    assert s["sync_interval_seconds"] == 3600 or isinstance(s["sync_interval_seconds"], int)
    assert "bells" in s and isinstance(s["bells"], dict)
    assert s["bells"]["1"] == ["09:00", "10:20"]
    # restart_required must include the CORS/hosts/backup keys.
    assert "cors_allow_origins" in body["restart_required"]


def test_put_settings_persists_and_applies_live(_client, _isolated_settings):
    token = _login(_client)
    r = _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"sync_interval_seconds": 7200, "sync_token": "new-secret"},
    )
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["status"] == "ok"
    assert "sync_interval_seconds" in body["applied_live"]
    assert "sync_token" in body["applied_live"]
    # The override file now has the persisted values.
    data = json.loads(_isolated_settings.read_text(encoding="utf-8"))
    assert data["sync_interval_seconds"] == 7200
    assert data["sync_token"] == "new-secret"
    # The live module constants were updated.
    assert main.SYNC_INTERVAL_SECONDS == 7200
    assert main.SYNC_TOKEN == "new-secret"


def test_put_settings_validates_bells(_client):
    token = _login(_client)
    # Invalid time format
    r = _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"bells": {"1": ["25:00", "10:20"]}},
    )
    assert r.status_code == 400
    # Lesson number out of range
    r2 = _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"bells": {"9": ["09:00", "10:20"]}},
    )
    assert r2.status_code == 400


def test_put_settings_bells_applied_to_parser(_client):
    token = _login(_client)
    # The admin UI always sends all 8 pairs (it renders the full table), so a
    # bells save is a REPLACE, not a merge: pairs absent from the payload are
    # removed from BELLS. Send the full set here to mirror the UI.
    full_bells = {
        "1": ["08:30", "09:50"],
        "2": ["10:00", "11:20"],
        "3": ["11:30", "12:50"],
        "4": ["13:00", "14:20"],
        "5": ["14:30", "15:50"],
        "6": ["16:00", "17:20"],
        "7": ["17:30", "18:50"],
        "8": ["19:00", "20:20"],
    }
    r = _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"bells": full_bells},
    )
    assert r.status_code == 200
    from parser import BELLS
    assert BELLS[1] == ("08:30", "09:50")
    assert BELLS[2] == ("10:00", "11:20")
    # A partial save (only pair 1) wipes the others — documented behaviour.
    r2 = _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"bells": {"1": ["07:00", "08:20"]}},
    )
    assert r2.status_code == 200
    assert BELLS[1] == ("07:00", "08:20")
    assert 2 not in BELLS


def test_put_settings_validates_int_range(_client):
    token = _login(_client)
    r = _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"sync_interval_seconds": 10},  # below 60
    )
    assert r.status_code == 400


def test_put_settings_validates_portal_url(_client):
    token = _login(_client)
    r = _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"portal_url": "ftp://bad"},
    )
    assert r.status_code == 400


def test_put_settings_portal_url_empty_clears_override(_client, _isolated_settings):
    """Setting portal_url to "" clears the override and restores the scraper
    default — mirrors how sync_token treats "" as "no token"."""
    import scraper
    token = _login(_client)
    # Set a custom URL first.
    _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"portal_url": "https://custom.example.edu/portal"},
    )
    assert scraper.PORTAL_URL == "https://custom.example.edu/portal"
    # Clear it with an empty string.
    r = _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"portal_url": ""},
    )
    assert r.status_code == 200
    assert scraper.PORTAL_URL == "https://kart.edu.ua/osvita/portal-rz"


def test_put_settings_empty_body_400(_client):
    token = _login(_client)
    r = _client.put("/api/v1/admin/settings", headers=_auth_headers(token), json={})
    assert r.status_code == 400


def test_settings_file_survives_module_reload(_client, _isolated_settings):
    """A save_settings call writes to disk; load_settings reads it back."""
    token = _login(_client)
    _client.put(
        "/api/v1/admin/settings",
        headers=_auth_headers(token),
        json={"sync_workers": 8},
    )
    s = settings_mod.load_settings()
    assert s["sync_workers"] == 8


# ---------------------------------------------------------------------------
# Sync trigger
# ---------------------------------------------------------------------------

def test_admin_sync_trigger_starts(_client, monkeypatch):
    """The admin route can start a sync without X-Sync-Token (the session token
    IS the authorization). We stub _start_sync to a version that returns True
    (started) so we don't race with the background sync loop, and assert the
    admin route surfaces the started status."""
    main.limiter._storage.reset()

    called = {"force": None}

    def fake_start_sync(force=False):
        called["force"] = force
        # Don't actually set the running flag — the admin route checks it
        # before calling _start_sync, so returning True here is enough to
        # exercise the "started" branch.
        return True

    monkeypatch.setattr(main, "_start_sync", fake_start_sync)
    main._sync_running.clear()
    token = _login(_client)
    r = _client.post("/api/v1/admin/sync", headers=_auth_headers(token), json={"force": False})
    assert r.status_code == 202
    assert r.json()["status"] == "started"
    assert called["force"] is False


def test_admin_sync_already_running(_client, monkeypatch):
    token = _login(_client)
    # Set the running flag manually to simulate an in-flight sync.
    main._sync_running.set()
    try:
        r = _client.post("/api/v1/admin/sync", headers=_auth_headers(token), json={"force": False})
        assert r.status_code == 202
        assert r.json()["status"] == "already_running"
    finally:
        main._sync_running.clear()


def test_admin_sync_status(_client):
    token = _login(_client)
    r = _client.get("/api/v1/admin/sync/status", headers=_auth_headers(token))
    assert r.status_code == 200
    body = r.json()
    assert "sync_in_progress" in body
    assert "last_stats" in body
    assert "sync_interval_seconds" in body


def test_admin_sync_requires_auth(_client):
    r = _client.post("/api/v1/admin/sync", json={"force": False})
    assert r.status_code == 401


# ---------------------------------------------------------------------------
# Manual uploads (session-authenticated variants)
# ---------------------------------------------------------------------------

def _minimal_pdf() -> bytes:
    """A tiny valid PDF (reuse the one from test_main)."""
    stream = (
        "BT /F1 12 Tf 20 100 Td (101-LLG-326 24.11.2026) Tj "
        "0 -15 Td (1) Tj 0 -15 Td (Math 2.123) Tj ET"
    ).encode("latin-1")
    header = (
        b"%PDF-1.4\n1 0 obj << /Type /Catalog /Pages 2 0 R >> endobj\n"
        b"2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n"
        b"3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 144] "
        b"/Contents 4 0 R /Resources << /Font << /F1 5 0 R >> >> >> endobj\n"
    )
    stream_obj = (
        b"4 0 obj << /Length " + str(len(stream)).encode() + b" >> stream\n"
        + stream + b"\n" + b"endstream endobj\n"
    )
    footer = (
        b"5 0 obj << /Type /Font /Subtype /Type1 /BaseFont /Helvetica >> endobj\n"
        b"xref\n0 6\n0000000000 65535 f \ntrailer << /Size 6 /Root 1 0 R >>\nstartxref\n0\n%%EOF\n"
    )
    return header + stream_obj + footer


def test_admin_upload_works_with_session(_client):
    token = _login(_client)
    r = _client.post(
        "/api/v1/admin/secure/uploads",
        headers=_auth_headers(token),
        files={"file": ("rozklad.pdf", _minimal_pdf(), "application/pdf")},
        data={"note": "від куратора"},
    )
    assert r.status_code == 201, r.text
    body = r.json()
    assert body["status"] == "ok"
    assert body["original_name"] == "rozklad.pdf"
    assert body["lessons_added"] >= 1


def test_admin_upload_rejects_non_pdf(_client):
    token = _login(_client)
    r = _client.post(
        "/api/v1/admin/secure/uploads",
        headers=_auth_headers(token),
        files={"file": ("not.txt", b"hello", "text/plain")},
    )
    assert r.status_code == 400


def test_admin_list_uploads(_client):
    token = _login(_client)
    # Upload one
    _client.post(
        "/api/v1/admin/secure/uploads",
        headers=_auth_headers(token),
        files={"file": ("r.pdf", _minimal_pdf(), "application/pdf")},
    )
    r = _client.get("/api/v1/admin/secure/uploads", headers=_auth_headers(token))
    assert r.status_code == 200
    assert len(r.json()["uploads"]) >= 1


def test_admin_delete_upload(_client):
    token = _login(_client)
    up = _client.post(
        "/api/v1/admin/secure/uploads",
        headers=_auth_headers(token),
        files={"file": ("r.pdf", _minimal_pdf(), "application/pdf")},
    )
    mid = up.json()["manual_id"]
    r = _client.delete(f"/api/v1/admin/secure/uploads/{mid}", headers=_auth_headers(token))
    assert r.status_code == 200
    assert r.json()["status"] == "deleted"
    # Deleting again is 404.
    again = _client.delete(f"/api/v1/admin/secure/uploads/{mid}", headers=_auth_headers(token))
    assert again.status_code == 404


def test_admin_uploads_require_auth(_client):
    r = _client.get("/api/v1/admin/secure/uploads")
    assert r.status_code == 401


# ---------------------------------------------------------------------------
# Stats / changes / lessons / groups / teachers / bells
# ---------------------------------------------------------------------------

def test_admin_stats_empty(_client):
    token = _login(_client)
    r = _client.get("/api/v1/admin/stats", headers=_auth_headers(token))
    assert r.status_code == 200
    body = r.json()
    assert body["lessons"] == 0
    assert body["by_source"] == {}


def test_admin_stats_with_data(_client):
    token = _login(_client)
    database.replace_source_lessons(
        source_url="https://portal.example/x.pdf",
        file_hash="abc",
        items=[{
            "date": "24.11.2026", "group": "101-LLG-326", "lesson_number": 1,
            "time_start": "09:00", "time_end": "10:20", "subject": "Math",
            "lesson_type": "лк", "teacher": "Бабенко А. О.", "raw": "r",
        }],
    )
    r = _client.get("/api/v1/admin/stats", headers=_auth_headers(token))
    assert r.status_code == 200
    assert r.json()["lessons"] == 1
    assert r.json()["by_source"]["portal"] == 1


def test_admin_changes(_client):
    token = _login(_client)
    r = _client.get("/api/v1/admin/changes", headers=_auth_headers(token))
    assert r.status_code == 200
    assert "changes" in r.json()


def test_admin_lessons_browse(_client):
    token = _login(_client)
    database.replace_source_lessons(
        source_url="https://portal.example/x.pdf",
        file_hash="abc",
        items=[{
            "date": "24.11.2026", "group": "101-LLG-326", "lesson_number": 1,
            "time_start": "09:00", "time_end": "10:20", "subject": "Math",
            "lesson_type": "лк", "teacher": "Бабенко А. О.", "raw": "r",
        }],
    )
    r = _client.get(
        "/api/v1/admin/lessons?group=101-LLG-326",
        headers=_auth_headers(token),
    )
    assert r.status_code == 200
    body = r.json()
    assert body["total"] == 1
    assert body["items"][0]["subject"] == "Math"


def test_admin_delete_lesson(_client):
    token = _login(_client)
    database.replace_source_lessons(
        source_url="https://portal.example/x.pdf",
        file_hash="abc",
        items=[{
            "date": "24.11.2026", "group": "101-LLG-326", "lesson_number": 1,
            "time_start": "09:00", "time_end": "10:20", "subject": "Math",
            "lesson_type": "лк", "teacher": "Бабенко А. О.", "raw": "r",
        }],
    )
    with database.get_connection() as conn:
        lid = conn.execute("SELECT id FROM lessons LIMIT 1").fetchone()[0]
    r = _client.delete(f"/api/v1/admin/lessons/{lid}", headers=_auth_headers(token))
    assert r.status_code == 200
    assert r.json()["status"] == "deleted"
    # Deleting again is 404.
    again = _client.delete(f"/api/v1/admin/lessons/{lid}", headers=_auth_headers(token))
    assert again.status_code == 404


def test_admin_groups_endpoint(_client):
    token = _login(_client)
    database.replace_source_lessons(
        source_url="https://portal.example/x.pdf",
        file_hash="abc",
        items=[{
            "date": "24.11.2026", "group": "101-LLG-326", "lesson_number": 1,
            "time_start": "09:00", "time_end": "10:20", "subject": "Math",
            "lesson_type": "лк", "teacher": "Бабенко А. О.", "raw": "r",
        }],
    )
    r = _client.get("/api/v1/admin/groups", headers=_auth_headers(token))
    assert r.status_code == 200
    assert "101-LLG-326" in r.json()["groups"]


def test_admin_teachers_endpoint(_client):
    token = _login(_client)
    database.replace_source_lessons(
        source_url="https://portal.example/x.pdf",
        file_hash="abc",
        items=[{
            "date": "24.11.2026", "group": "101-LLG-326", "lesson_number": 1,
            "time_start": "09:00", "time_end": "10:20", "subject": "Math",
            "lesson_type": "лк", "teacher": "Бабенко А. О.", "raw": "r",
        }],
    )
    r = _client.get("/api/v1/admin/teachers", headers=_auth_headers(token))
    assert r.status_code == 200
    assert "Бабенко А. О." in r.json()["teachers"]


def test_admin_bells_endpoint(_client):
    token = _login(_client)
    r = _client.get("/api/v1/admin/bells", headers=_auth_headers(token))
    assert r.status_code == 200
    bells = r.json()["bells"]
    assert len(bells) == 8
    assert bells[0]["lesson"] == 1
    assert bells[0]["start"] == "09:00"


# ---------------------------------------------------------------------------
# Backup status (backup disabled in tests → 400 on actions, 200 on status)
# ---------------------------------------------------------------------------

def test_admin_backup_status_disabled(_client):
    token = _login(_client)
    r = _client.get("/api/v1/admin/backup/status", headers=_auth_headers(token))
    assert r.status_code == 200
    assert r.json()["enabled"] is False


def test_admin_backup_now_400_when_disabled(_client):
    token = _login(_client)
    r = _client.post("/api/v1/admin/backup", headers=_auth_headers(token))
    assert r.status_code == 400


def test_admin_backup_restore_400_when_disabled(_client):
    token = _login(_client)
    r = _client.post("/api/v1/admin/backup/restore", headers=_auth_headers(token))
    assert r.status_code == 400


# ---------------------------------------------------------------------------
# Public info endpoint
# ---------------------------------------------------------------------------

def test_admin_info_public(_client):
    r = _client.get("/api/v1/admin/info")
    assert r.status_code == 200
    body = r.json()
    assert body["auth_required"] is True
    # The keep-alive hint helps the admin set up cron-job.org without docs.
    assert body["keepalive_url"].endswith("/ping")
    assert body["keepalive_interval_minutes"] == 10


# ---------------------------------------------------------------------------
# Auth module unit tests (no HTTP)
# ---------------------------------------------------------------------------

def test_verify_credentials_correct():
    assert auth.verify_credentials("admin", "as12as") is True


def test_verify_credentials_wrong_password():
    assert auth.verify_credentials("admin", "wrong") is False


def test_verify_credentials_wrong_username():
    assert auth.verify_credentials("root", "as12as") is False


def test_issue_and_verify_session_roundtrip():
    t = auth.issue_session("admin")
    payload = auth.verify_session(t)
    assert payload is not None
    assert payload["u"] == "admin"
    assert payload["exp"] > 0


def test_verify_session_rejects_tampered():
    t = auth.issue_session("admin")
    # Flip a character in the payload half.
    payload_b64, sig_b64 = t.split(".", 1)
    tampered = payload_b64[:-1] + ("A" if payload_b64[-1] != "A" else "B")
    assert auth.verify_session(tampered + "." + sig_b64) is None


def test_verify_session_rejects_wrong_user():
    """A token issued for a different username is rejected even if the signature
    is valid for the server secret — because we bind to ADMIN_USERNAME."""
    # Build a token signed with the right secret but for a different user by
    # monkeypatching ADMIN_USERNAME temporarily.
    import auth as _auth
    original = _auth.ADMIN_USERNAME
    _auth.ADMIN_USERNAME = "other"
    try:
        t = _auth.issue_session("other")
    finally:
        _auth.ADMIN_USERNAME = original
    # Now verify against the real admin username — must fail.
    assert _auth.verify_session(t) is None


def test_verify_session_rejects_expired(monkeypatch):
    """An expired token is rejected."""
    import auth as _auth
    import time as _time
    t = _auth.issue_session("admin")
    # Rewind the clock by patching time.time to return a future timestamp.
    real_time = _time.time
    monkeypatch.setattr(_time, "time", lambda: real_time() + _auth.SESSION_TTL + 1)
    # The exp inside the token is fixed; verify_session compares to time.time().
    assert _auth.verify_session(t) is None
