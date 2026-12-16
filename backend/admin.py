"""Admin API router: authentication + every setting the operator can change.

All admin routes live under ``/api/v1/admin`` (and the login route at
``/api/v1/admin/login``). The single-page UI is served from
``/admin`` (HTML) — see ``static/admin.html``.

Auth model:
- ``POST /api/v1/admin/login`` checks username/password (PBKDF2) and returns a
  stateless HMAC-signed session token.
- Every other admin route reads the token from the ``Authorization: Bearer
  <token>`` header (or the ``admin_session`` cookie, for browser fetch) and
  rejects with 401 if invalid/expired.
- ``_require_admin`` is the single dependency every protected route uses, so
  the gate is in exactly one place.

What the operator can do from the panel:
1. View & edit ALL settings (sync interval, sync token, CORS, allowed hosts,
   upload limit, portal URL, sync workers, backup S3 config, retention).
2. Edit the bell schedule (8 pairs × start/end times).
3. Trigger a sync (force or normal) and watch the running flag.
4. Upload / list / delete curator PDFs (manual source).
5. Trigger an off-site backup and restore the latest one.
6. Browse recent change-log entries.
7. Inspect the live DB stats (lessons, groups, teachers, coverage).
8. Browse & search the actual lessons (with delete, for cleanup).

Routes that already existed (``/api/v1/admin/upload``, ``/uploads``,
``/uploads/{id}``) stay on their X-Sync-Token gate for back-compat with the
existing tests and the curator workflow; this router adds the
session-token-authenticated equivalents under ``/api/v1/admin/secure/...`` and
exposes the SAME underlying database helpers.
"""

from __future__ import annotations

import io
import logging
import time
from typing import Any

from fastapi import (
    APIRouter,
    Depends,
    File,
    Form,
    HTTPException,
    Query,
    Request,
    UploadFile,
    status,
)
from fastapi.responses import JSONResponse

import auth
import backup
import database
import analytics
import settings as settings_mod
from ratelimit import limiter
from scraper import sha256_bytes
from parser import parse_schedule_pdf_detailed
from quality import sanitize_lessons

logger = logging.getLogger("ukrduzt-admin")

router = APIRouter(prefix="/api/v1/admin", tags=["admin"])


# ---------------------------------------------------------------------------
# Auth dependency
# ---------------------------------------------------------------------------

def _extract_token(request: Request) -> str | None:
    """Pull the session token from the Authorization header or the cookie."""
    header = request.headers.get("authorization", "")
    if header.lower().startswith("bearer "):
        return header[7:].strip() or None
    cookie = request.cookies.get("admin_session")
    return cookie.strip() if cookie else None


def _require_admin(request: Request) -> dict[str, Any]:
    """Dependency: 401 if the request lacks a valid admin session."""
    token = _extract_token(request)
    payload = auth.verify_session(token)
    if payload is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Необхідно увійти в адмін-панель",
            headers={"WWW-Authenticate": "Bearer"},
        )
    return payload


# ---------------------------------------------------------------------------
# Login / logout / session info
# ---------------------------------------------------------------------------

@router.post("/login")
@limiter.limit("10/minute")
def admin_login(request: Request, body: dict[str, Any]):
    """Authenticate and issue a session token.

    The body is ``{"username": "...", "password": "..."}``. On success returns
    ``{"token": "...", "expires_in": seconds, "username": "admin"}`` and sets
    an HttpOnly ``admin_session`` cookie so a browser fetch carries it without
    JS touching it.

    Rate-limited at the FastAPI app level (see main.py) to 10/min per IP so a
    brute-force on the password can't progress faster than PBKDF2 + the limiter
    allow. A 250ms floor on every attempt (success or fail) also smooths the
    timing side-channel.
    """
    username = str(body.get("username", "")).strip()
    password = str(body.get("password", ""))

    # Small fixed delay so a wrong-password attempt is no faster than a right
    # one (timing side-channel) and brute-force is throttled even without the
    # rate limiter.
    start = time.monotonic()
    ok = auth.verify_credentials(username, password)
    elapsed = time.monotonic() - start
    if elapsed < auth.MIN_LOGIN_DELAY:
        time.sleep(auth.MIN_LOGIN_DELAY - elapsed)

    if not ok:
        # Don't reveal which field was wrong.
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Невірний логін або пароль",
        )

    token = auth.issue_session(auth.ADMIN_USERNAME)
    expires_in = auth.SESSION_TTL
    resp = JSONResponse(
        {
            "token": token,
            "expires_in": expires_in,
            "username": auth.ADMIN_USERNAME,
        }
    )
    # SameSite=Strict blocks CSRF: a cross-site request can't carry the cookie.
    # secure is set when the request came over HTTPS; on plain HTTP (local dev,
    # TestClient) we omit it so the browser actually stores and re-sends the
    # cookie. The Bearer header path works regardless, so this only affects
    # the cookie-based convenience flow.
    is_https = request.url.scheme == "https" or request.headers.get("x-forwarded-proto") == "https"
    cookie_kwargs = {
        "key": "admin_session",
        "value": token,
        "max_age": expires_in,
        "httponly": True,
        "samesite": "strict",
        "path": "/",
    }
    if is_https:
        cookie_kwargs["secure"] = True
    resp.set_cookie(**cookie_kwargs)
    return resp


@router.post("/logout")
def admin_logout(_: dict[str, Any] = Depends(_require_admin)):
    """Clear the session cookie. The token itself is stateless, so logout is
    client-side (drop the token); this route exists so a "Logout" button has
    a clean endpoint to call and the cookie is cleared server-side."""
    resp = JSONResponse({"status": "ok"})
    resp.delete_cookie("admin_session", path="/")
    return resp


@router.get("/session")
def admin_session(payload: dict[str, Any] = Depends(_require_admin)):
    """Return the current session's remaining lifetime for the UI to show."""
    return {
        "username": payload.get("u"),
        "expires_in": auth.session_remaining_seconds(payload),
    }


# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

@router.get("/settings")
def get_settings(_: dict[str, Any] = Depends(_require_admin)):
    """Return the effective settings + which keys need a restart to apply."""
    s = settings_mod.load_settings()
    return {
        "settings": s,
        "restart_required": settings_mod.restart_required_keys(),
        "defaults": {
            "sync_interval_seconds": 3600,
            "max_upload_bytes": 20 * 1024 * 1024,
            "sync_workers": 4,
            "backup_keep": 14,
        },
    }


@router.put("/settings")
def put_settings(
    body: dict[str, Any],
    _: dict[str, Any] = Depends(_require_admin),
):
    """Merge a partial settings update into the persisted overrides.

    Validates the obvious types (ints are ints, bells is a dict of {num:
    [start, end]}, etc.) so a typo doesn't brick the sync loop. Returns the
    new effective settings and which keys took effect live vs need a restart.
    """
    clean = _validate_settings(body)
    if not clean:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Порожнє або невалідне тіло запиту",
        )
    # save_settings persists + applies the live-mutable keys in one shot and
    # returns both the merged dict and which keys took effect immediately.
    merged, applied = settings_mod.save_settings(clean)
    return {
        "status": "ok",
        "settings": merged,
        "applied_live": applied,
        "restart_required": [
            k for k in settings_mod.restart_required_keys() if k in clean
        ],
    }


def _validate_settings(body: dict[str, Any]) -> dict[str, Any]:
    """Coerce & validate the fields the admin is allowed to edit. Unknown keys
    are dropped (defense in depth: the UI can't smuggle in arbitrary keys)."""
    out: dict[str, Any] = {}

    if "sync_interval_seconds" in body:
        try:
            v = int(body["sync_interval_seconds"])
        except (TypeError, ValueError):
            raise HTTPException(400, "sync_interval_seconds має бути цілим")
        if v < 60 or v > 24 * 3600:
            raise HTTPException(400, "sync_interval_seconds має бути 60..86400")
        out["sync_interval_seconds"] = v

    if "sync_token" in body:
        v = str(body["sync_token"] or "").strip()
        # Empty string == "no token" (open dev mode), which is allowed.
        out["sync_token"] = v

    if "cors_allow_origins" in body:
        v = str(body["cors_allow_origins"] or "").strip()
        out["cors_allow_origins"] = v or "*"

    if "allowed_hosts" in body:
        v = str(body["allowed_hosts"] or "").strip()
        out["allowed_hosts"] = v or "*"

    if "max_upload_bytes" in body:
        try:
            v = int(body["max_upload_bytes"])
        except (TypeError, ValueError):
            raise HTTPException(400, "max_upload_bytes має бути цілим")
        if v < 1024 or v > 200 * 1024 * 1024:
            raise HTTPException(400, "max_upload_bytes має бути 1KB..200MB")
        out["max_upload_bytes"] = v

    if "portal_url" in body:
        v = str(body["portal_url"] or "").strip()
        if v and not v.startswith(("http://", "https://")):
            raise HTTPException(400, "portal_url має починатися з http(s)://")
        out["portal_url"] = v

    if "sync_workers" in body:
        try:
            v = int(body["sync_workers"])
        except (TypeError, ValueError):
            raise HTTPException(400, "sync_workers має бути цілим")
        if v < 1 or v > 16:
            raise HTTPException(400, "sync_workers має бути 1..16")
        out["sync_workers"] = v

    if "backup_s3_bucket" in body:
        out["backup_s3_bucket"] = str(body["backup_s3_bucket"] or "").strip()
    if "backup_s3_endpoint" in body:
        out["backup_s3_endpoint"] = str(body["backup_s3_endpoint"] or "").strip()
    if "backup_s3_access_key" in body:
        out["backup_s3_access_key"] = str(body["backup_s3_access_key"] or "").strip()
    if "backup_s3_secret_key" in body:
        out["backup_s3_secret_key"] = str(body["backup_s3_secret_key"] or "").strip()
    if "backup_s3_region" in body:
        out["backup_s3_region"] = str(body["backup_s3_region"] or "").strip()

    if "backup_keep" in body:
        try:
            v = int(body["backup_keep"])
        except (TypeError, ValueError):
            raise HTTPException(400, "backup_keep має бути цілим")
        if v < 1 or v > 365:
            raise HTTPException(400, "backup_keep має бути 1..365")
        out["backup_keep"] = v

    if "bells" in body:
        bells_in = body["bells"]
        if not isinstance(bells_in, dict):
            raise HTTPException(400, "bells має бути об'єктом {1: [start, end], ...}")
        bells_out: dict[str, list[str]] = {}
        for k, v in bells_in.items():
            try:
                num = int(k)
            except (TypeError, ValueError):
                raise HTTPException(400, f"Ключ bells {k!r} не є номером пари")
            if num < 1 or num > 8:
                raise HTTPException(400, f"Номер пари {num} поза діапазоном 1..8")
            if not isinstance(v, (list, tuple)) or len(v) != 2:
                raise HTTPException(400, f"Пара {num}: час має бути [start, end]")
            start, end = str(v[0]).strip(), str(v[1]).strip()
            if not _is_hhmm(start) or not _is_hhmm(end):
                raise HTTPException(400, f"Пара {num}: час має бути ГГ:ХХ")
            bells_out[str(num)] = [start, end]
        out["bells"] = bells_out

    return out


def _is_hhmm(s: str) -> bool:
    if ":" not in s or len(s) != 5:
        return False
    try:
        h, m = s.split(":")
        return 0 <= int(h) <= 23 and 0 <= int(m) <= 59
    except ValueError:
        return False


# ---------------------------------------------------------------------------
# Sync control
# ---------------------------------------------------------------------------

@router.post("/sync")
def admin_trigger_sync(
    body: dict[str, Any] | None = None,
    payload: dict[str, Any] = Depends(_require_admin),
):
    """Trigger a sync. The admin is already authenticated, so no X-Sync-Token
    is needed — the session token IS the authorization. ``force=true`` in the
    body re-parses even unchanged files."""
    # Import here to avoid a circular import at module load (main imports us).
    import main as _main
    force = bool((body or {}).get("force", False))
    if _main._sync_running.is_set():
        return JSONResponse(
            status_code=status.HTTP_202_ACCEPTED,
            content={
                "status": "already_running",
                "last_stats": _main._last_sync_stats,
                "last_error": _main._last_sync_error,
            },
        )
    started = _main._start_sync(force=force)
    return JSONResponse(
        status_code=status.HTTP_202_ACCEPTED,
        content={
            "status": "started" if started else "already_running",
            "force": force,
            "last_stats": _main._last_sync_stats,
            "last_error": _main._last_sync_error,
        },
    )


@router.get("/sync/status")
def admin_sync_status(_: dict[str, Any] = Depends(_require_admin)):
    """Live sync status: running flag, last stats, last error, initial-done."""
    import main as _main
    return {
        "sync_in_progress": _main._sync_running.is_set(),
        "initial_sync_done": _main._initial_sync_done,
        "last_stats": _main._last_sync_stats,
        "last_error": _main._last_sync_error,
        "sync_interval_seconds": _main.SYNC_INTERVAL_SECONDS,
    }


# ---------------------------------------------------------------------------
# Manual uploads (curator PDFs)
# ---------------------------------------------------------------------------

@router.get("/secure/uploads")
def admin_list_uploads(_: dict[str, Any] = Depends(_require_admin)):
    return {"uploads": database.list_manual_files()}


@router.post("/secure/uploads")
async def admin_upload(
    file: UploadFile = File(..., description="PDF-файл розкладу від куратора"),
    note: str | None = Form(default=None),
    payload: dict[str, Any] = Depends(_require_admin),
):
    """Parse and persist a curator-uploaded schedule PDF (session-authed)."""
    import main as _main

    original_name = (file.filename or "manual.pdf").strip()
    lower = original_name.lower()
    if not lower.endswith(".pdf"):
        raise HTTPException(400, "Підтримуються лише PDF-файли (.pdf)")

    raw = await _main._read_pdf_upload(file)
    try:
        bundle = parse_schedule_pdf_detailed(io.BytesIO(raw), filename=original_name)
    except Exception as exc:
        logger.warning("Admin upload parse failed for %s: %s", original_name, exc)
        raise HTTPException(422, f"Не вдалося розібрати PDF: {exc}") from exc

    lessons = sanitize_lessons(bundle.get("lessons") or [])
    warnings = bundle.get("warnings") or []
    if not lessons:
        raise HTTPException(422, "У файлі не знайдено жодної пари")

    file_hash = sha256_bytes(raw)
    try:
        result = database.add_manual_file(
            original_name=original_name,
            file_hash=file_hash,
            items=lessons,
            warnings_count=len(warnings),
            note=note,
        )
    except Exception as exc:
        logger.warning("Admin upload persist failed for %s: %s", original_name, exc)
        raise HTTPException(500, f"Помилка збереження: {exc}") from exc

    backup.backup_database(reason="manual")
    return JSONResponse(
        status_code=status.HTTP_201_CREATED,
        content={
            "status": "ok",
            "manual_id": result["manual_id"],
            "source_url": result["source_url"],
            "lessons_added": result["lessons"],
            "warnings_count": len(warnings),
            "original_name": original_name,
            "note": note,
        },
    )


@router.delete("/secure/uploads/{manual_id}")
def admin_delete_upload(
    manual_id: int,
    _: dict[str, Any] = Depends(_require_admin),
):
    deleted = database.delete_manual_file(manual_id)
    if not deleted:
        raise HTTPException(404, f"Файл із id={manual_id} не знайдено")
    return {"status": "deleted", "manual_id": manual_id}


# ---------------------------------------------------------------------------
# Backup control
# ---------------------------------------------------------------------------

@router.post("/backup")
def admin_backup_now(_: dict[str, Any] = Depends(_require_admin)):
    """Upload a snapshot of the live DB to the configured bucket right now."""
    if not backup.is_enabled():
        raise HTTPException(
            400,
            "Бекап не налаштований: задайте BACKUP_S3_* (див. Налаштування).",
        )
    key = backup.backup_database(reason="admin")
    if key is None:
        raise HTTPException(500, "Бекап не вдався — див. логи сервера.")
    return {"status": "ok", "key": key}


@router.post("/backup/restore")
def admin_restore_backup(_: dict[str, Any] = Depends(_require_admin)):
    """Pull the latest backup from the bucket and restore it over the live DB.

    Destructive: overwrites the local DB. The admin panel asks for a confirm
    in JS; the server side just does it.
    """
    if not backup.is_enabled():
        raise HTTPException(400, "Бекап не налаштований.")
    # restore_if_empty() only restores when the local DB is empty of lessons;
    # here we want a forced restore, so we delete lessons first.
    try:
        with database.get_connection() as conn:
            conn.execute("DELETE FROM lessons")
            conn.commit()
        restored = backup.restore_if_empty()
    except Exception as exc:
        raise HTTPException(500, f"Помилка відновлення: {exc}") from exc
    return {"status": "restored" if restored else "no_backup_or_disabled", "restored": restored}


@router.get("/backup/status")
def admin_backup_status(_: dict[str, Any] = Depends(_require_admin)):
    return {
        "enabled": backup.is_enabled(),
        "bucket": backup._S3_BUCKET or None,
        "endpoint": backup._S3_ENDPOINT or None,
        "keep": backup._KEEP,
    }


# ---------------------------------------------------------------------------
# DB stats, changes, lessons browsing
# ---------------------------------------------------------------------------

@router.get("/stats")
def admin_stats(_: dict[str, Any] = Depends(_require_admin)):
    """Reuse the public /stats helper logic but behind auth."""
    from quality import is_valid_group, is_valid_teacher, quality_report
    with database.get_connection() as conn:
        rows = conn.execute(
            """
            SELECT date, group_name, lesson_number, subject, room,
                   lesson_type, teacher, meeting_url
            FROM lessons
            """
        ).fetchall()
        items = [
            {
                "date": r["date"], "group": r["group_name"],
                "lesson_number": r["lesson_number"], "subject": r["subject"],
                "room": r["room"], "lesson_type": r["lesson_type"],
                "teacher": r["teacher"], "meeting_url": r["meeting_url"],
            }
            for r in rows
        ]
    report = quality_report(items)
    report["valid_groups"] = sum(1 for i in items if is_valid_group(i.get("group")))
    report["valid_teachers_rows"] = sum(
        1 for i in items if is_valid_teacher(i.get("teacher"))
    )
    # Per-source breakdown so the admin sees portal vs manual row counts.
    with database.get_connection() as conn:
        counts = conn.execute(
            "SELECT source_type, COUNT(*) AS n FROM lessons GROUP BY source_type"
        ).fetchall()
    report["by_source"] = {r["source_type"]: r["n"] for r in counts}
    return report


@router.get("/changes")
def admin_changes(
    limit: int = Query(50, ge=1, le=500),
    _: dict[str, Any] = Depends(_require_admin),
):
    return {"changes": database.get_recent_changes(limit=limit)}


@router.get("/lessons")
def admin_list_lessons(
    group: str | None = Query(None),
    teacher: str | None = Query(None),
    date: str | None = Query(None),
    source: str | None = Query(None, pattern="^(portal|manual|all)$"),
    limit: int = Query(200, ge=1, le=2000),
    _: dict[str, Any] = Depends(_require_admin),
):
    """Browse the schedule with the same query_lessons the public API uses,
    but without the public rate limit and with a higher row cap."""
    items = database.query_lessons(
        group=group, teacher=teacher, date=date, source_type=source
    )
    return {"items": items[:limit], "total": len(items), "truncated": len(items) > limit}


@router.delete("/lessons/{lesson_id}")
def admin_delete_lesson(
    lesson_id: int,
    _: dict[str, Any] = Depends(_require_admin),
):
    """Delete a single lesson row by id (admin cleanup of a wrong pair).

    This bypasses the source_url-based replacement path; it's a direct row
    delete. The change_logs entry records it as a manual admin action.
    """
    with database.get_connection() as conn:
        cur = conn.execute("DELETE FROM lessons WHERE id = ?", (lesson_id,))
        deleted = cur.rowcount > 0
        if deleted:
            conn.execute(
                "INSERT INTO change_logs (source_url, added_count, removed_count, warnings_count) "
                "VALUES (?, 0, 1, 0)",
                (f"admin://delete/{lesson_id}",),
            )
        conn.commit()
    if not deleted:
        raise HTTPException(404, f"Пару з id={lesson_id} не знайдено")
    return {"status": "deleted", "lesson_id": lesson_id}


@router.get("/groups")
def admin_list_groups(
    source: str | None = Query(None, pattern="^(portal|manual|all)$"),
    _: dict[str, Any] = Depends(_require_admin),
):
    return {"groups": database.list_groups(source_type=source)}


@router.get("/teachers")
def admin_list_teachers(
    source: str | None = Query(None, pattern="^(portal|manual|all)$"),
    _: dict[str, Any] = Depends(_require_admin),
):
    return {"teachers": database.list_teachers(source_type=source)}


@router.get("/bells")
def admin_get_bells(_: dict[str, Any] = Depends(_require_admin)):
    """Return the current (possibly admin-edited) bell schedule."""
    from parser import BELLS
    return {
        "bells": [
            {"lesson": num, "start": start, "end": end}
            for num, (start, end) in sorted(BELLS.items())
        ]
    }


# ---------------------------------------------------------------------------
# Usage analytics — "who is following which group"
# ---------------------------------------------------------------------------
# All four endpoints read from analytics.py, which counts DISTINCT device_ids
# (the Flutter app's X-Device-Id UUID) hitting /api/v1/schedule, /widget, and
# /schedule.ics. A student behind a dorm NAT counts as one device, not 200 —
# which is why we rely on the client-supplied UUID, not the IP. When no UUID
# is present (legacy clients) we fall back to a UA+IP hash and flag the number
# as "approximate" so the operator knows not to trust it for decisions.

@router.get("/analytics/overview")
def admin_analytics_overview(
    days: int = Query(7, ge=1, le=90),
    _: dict[str, Any] = Depends(_require_admin),
):
    """Top-level numbers for the Students tab stat cards."""
    return analytics.overview(days=days)


@router.get("/analytics/groups")
def admin_analytics_groups(
    days: int = Query(7, ge=1, le=90),
    limit: int = Query(20, ge=1, le=100),
    _: dict[str, Any] = Depends(_require_admin),
):
    """Per-group table: active devices, requests, last-seen, churn flag."""
    return {"groups": analytics.top_groups(limit=limit, days=days), "days": days}


@router.get("/analytics/heatmap")
def admin_analytics_heatmap(
    days: int = Query(14, ge=1, le=90),
    _: dict[str, Any] = Depends(_require_admin),
):
    """Requests bucketed by (day-of-week Mon-Sun, hour 0-23) for the heatmap."""
    return {"cells": analytics.hourly_heatmap(days=days), "days": days}


@router.get("/analytics/trends")
def admin_analytics_trends(
    days: int = Query(30, ge=1, le=365),
    _: dict[str, Any] = Depends(_require_admin),
):
    """Daily active devices + total requests over the last N days."""
    return {"points": analytics.trend(days=days), "days": days}


# ---------------------------------------------------------------------------
# Info endpoints (no auth needed for login page metadata)
# ---------------------------------------------------------------------------

@router.get("/info")
def admin_info(request: Request):
    """Public metadata the login page needs (no auth): which username is
    expected is NOT exposed; only that admin auth is enabled. Also surfaces the
    keep-alive URL (absolute, derived from the incoming Host) so the admin
    panel can show a one-click cron-job.org setup hint."""
    base_url = str(request.base_url).rstrip("/")
    return {
        "auth_required": True,
        "session_ttl_seconds": auth.SESSION_TTL,
        # Lightweight keep-alive endpoint for cron-job.org (prevents Render's
        # free instance from spinning down after 15 min of inactivity).
        "keepalive_url": f"{base_url}/ping",
        "keepalive_interval_minutes": 10,
    }


__all__ = ["router"]
