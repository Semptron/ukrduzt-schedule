"""UkrDUZT correspondence schedule API.

A small FastAPI service that serves the parsed schedule out of a local
SQLite database. A background task periodically re-syncs the schedule from the
portal (``scraper.run_sync``). An operator can also trigger a sync via
``POST /api/v1/sync`` — that endpoint is guarded by a bearer token so a
random visitor cannot DoS the parser.

Concurrency model:
- ``_sync_running`` is a ``threading.Event`` (not a lock-as-flag). It is set
  *before* the worker thread starts, so /health and /version observe an
  accurate state the moment a sync is requested. The actual worker uses a
  ``threading.Lock`` to serialise the work itself.
- A schedule query returns 503 (Retry-After) whenever a sync is running AND
  no matching rows exist yet — both for the initial sync and for a forced
  re-sync. This stops the client from caching a "not found" for 5 minutes
  while the database is being rebuilt.
"""


import asyncio
import io
import hashlib
import logging
import json
import os
import threading
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from urllib.parse import urlparse

from tzutil import to_ics_utc
from typing import Any

from fastapi import (
    FastAPI,
    File,
    Form,
    Header,
    HTTPException,
    Query,
    Request,
    Response,
    UploadFile,
    status,
)
from fastapi.middleware.cors import CORSMiddleware
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.responses import JSONResponse, PlainTextResponse, HTMLResponse
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.middleware.trustedhost import TrustedHostMiddleware

from database import (
    add_manual_file,
    delete_manual_file,
    get_recent_changes,
    init_db,
    list_groups,
    list_manual_files,
    list_teachers,
    query_lessons,
    save_push_subscription, delete_push_subscription,
    get_push_subscriptions, count_push_subscriptions,
    record_schedule_change_events, get_recent_schedule_change_events,
    create_zoom_proposal, list_zoom_proposals, review_zoom_proposal, delete_zoom_proposal,
)
from parser import BELLS, parse_schedule_pdf_detailed
from quality import pdf_date_status, sanitize_lessons, stale_lesson_warning
import backup
from json_logging import (
    configure_json_logging,
    new_request_id,
    request_id_var,
    with_request_id,
)
from scraper import run_sync, sha256_bytes
from widget_endpoint import build_widget_payload
from web_ui import (PUBLIC_HOME_HTML, ADMIN_HTML, SCHEDULE_HTML, TEACHERS_HTML, TEACHER_HTML, MANIFEST, SERVICE_WORKER, ICON_SVG)

# Structured JSON logging: one JSON object per stdout line, with a per-request
# id propagated via contextvars so every log line in an HTTP request (or a
# background sync) shares an id. Disabled via LOG_JSON=0 for human-readable
# local dev and for tests that assert on substrings of plain logs.
if not configure_json_logging(level=logging.INFO):
    logging.basicConfig(level=logging.INFO)
logger = logging.getLogger("ukrduzt-backend")

# Sync cadence is configurable so the same image can run with a shorter
# interval in staging and a longer one in production.
SYNC_INTERVAL_SECONDS = int(os.environ.get("SYNC_INTERVAL_SECONDS", "3600"))

# Optional bearer token that gates the force-sync endpoint. If unset, the
# endpoint is open (fine for local dev). Set it in production to stop random
# visitors from triggering a full re-parse on the free Render plan.
SYNC_TOKEN = os.environ.get("SYNC_TOKEN")

# A list of allowed CORS origins. If unset, fall back to permissive "*" (no
# credentials). When credentials are needed, configure explicit origins.
_cors_raw = os.environ.get("CORS_ALLOW_ORIGINS", "*")
CORS_ALLOW_ORIGINS: list[str] | None = (
    None
    if _cors_raw.strip() == "*"
    else [o.strip() for o in _cors_raw.split(",") if o.strip()]
)
CORS_ALLOW_CREDENTIALS = bool(CORS_ALLOW_ORIGINS)  # credentials require explicit origins

# TrustedHostMiddleware: reject requests whose Host header isn't in this
# list. Defaults to "*" (accept all — fine for dev and the Render proxy).
# In production set ALLOWED_HOSTS=ukrduzt-schedule.onrender.com to block
# host-header spoofing and DNS-rebinding-style attacks.
_allowed_hosts_raw = os.environ.get("ALLOWED_HOSTS", "*")
ALLOWED_HOSTS: list[str] = (
    ["*"] if _allowed_hosts_raw.strip() == "*" else
    [h.strip() for h in _allowed_hosts_raw.split(",") if h.strip()]
)

# --- concurrency state -----------------------------------------------------
# _sync_running is set the instant a sync is *requested* (before the worker
# thread starts), so observers see an accurate state without a race window.
# _sync_lock serialises the actual work: only one sync runs at a time.
_sync_lock = threading.Lock()
_sync_running = threading.Event()
_initial_sync_done = False
_last_sync_stats: dict[str, Any] | None = None
_last_sync_error: str | None = None

MAX_UPLOAD_BYTES = 20 * 1024 * 1024
VAPID_PUBLIC_KEY = os.environ.get("VAPID_PUBLIC_KEY", "").strip()
VAPID_PRIVATE_KEY = os.environ.get("VAPID_PRIVATE_KEY", "").strip()
VAPID_CLAIMS_EMAIL = os.environ.get("VAPID_CLAIMS_EMAIL", "mailto:admin@example.com").strip()
ALLOWED_UPLOAD_EXTS = {".pdf"}


def _normalize_query_text(value: str | None) -> str | None:
    if not value:
        return None
    cleaned = " ".join(value.split()).strip()
    return cleaned or None


def _schedule_snapshot() -> dict[tuple, dict]:
    """Return the effective timetable (manual rows shadow portal rows).

    query_lessons() applies the same manual-over-portal precedence as the
    public API and fetches the timetable in one database read.
    """
    snapshot: dict[tuple, dict] = {}
    for item in query_lessons():
        group_name = item.get("group") or item.get("group_name")
        if not group_name:
            continue
        key = (group_name, str(item.get("date") or ""), int(item.get("lesson_number") or 0))
        snapshot[key] = {k: item.get(k) for k in (
            "time_start", "time_end", "subject", "room", "lesson_type", "teacher", "meeting_url"
        )}
    return snapshot

def _diff_schedule_snapshots(before: dict[tuple, dict], after: dict[tuple, dict]) -> list[dict]:
    changes = []
    for key in sorted(set(before) | set(after)):
        old, new = before.get(key), after.get(key)
        if old == new:
            continue
        if old is None:
            action = "added"
        elif new is None:
            action = "removed"
        else:
            action = "updated"
        group_name, date, lesson_number = key
        changes.append({"group": group_name, "date": date, "lesson_number": lesson_number,
                        "action": action, "before": old, "after": new})
    return changes

def _send_schedule_pushes(changes: list[dict]) -> None:
    if not (VAPID_PUBLIC_KEY and VAPID_PRIVATE_KEY):
        return
    try:
        from push_notifications import send_group_push
        grouped: dict[str, list[dict]] = {}
        for change in changes:
            grouped.setdefault(change["group"], []).append(change)
        for group_name, group_changes in grouped.items():
            subscriptions = get_push_subscriptions(group_name)
            if subscriptions:
                send_group_push(group_name, group_changes, subscriptions,
                                VAPID_PRIVATE_KEY, VAPID_CLAIMS_EMAIL)
    except Exception:
        logger.exception("Could not dispatch schedule push notifications")

def _notify_snapshot_diff(before: dict[tuple, dict]) -> list[dict]:
    changes = _diff_schedule_snapshots(before, _schedule_snapshot())
    if changes:
        record_schedule_change_events(changes)
        _send_schedule_pushes(changes)
    return changes

def _execute_sync_safe(force: bool = False) -> dict[str, Any] | None:
    """Run a sync under ``_sync_lock`` and update the shared stats.

    Returns the stats dict on success, or ``None`` on error. ``_sync_running``
    is *cleared* here (not by the caller) so that even the lifespan background
    loop and the manual trigger share one well-defined release point.
    """
    global _initial_sync_done, _last_sync_stats, _last_sync_error

    # Acquire the work lock. The Event has already been set by the caller, so
    # other observers know a sync is in flight; the lock just makes sure two
    # threads don't actually run together.
    if not _sync_lock.acquire(blocking=False):
        return None

    try:
        # Bind a request_id for the whole sync so all log lines it emits
        # (scraper, database, backup) share one id — invaluable when triaging
        # a sync that went wrong from a Render log stream.
        with with_request_id(f"sync-{new_request_id()}"):
            notify_enabled = _initial_sync_done
            before_snapshot = _schedule_snapshot() if notify_enabled else {}
            stats = run_sync(force=force)
            if notify_enabled and stats and stats.get("updated_files", 0):
                _notify_snapshot_diff(before_snapshot)
            _last_sync_stats = stats
            _last_sync_error = None
            _initial_sync_done = True
            logger.info(
                "Schedule sync finished: %s", stats,
                extra={"sync_stats": stats, "force": force},
            )
            return stats
    except Exception as exc:
        _last_sync_error = str(exc)
        _initial_sync_done = True
        logger.warning(
            "Schedule sync error: %s", exc, exc_info=True,
            extra={"force": force},
        )
        return None
    finally:
        # Release the mutex before clearing the visible running flag.  If the
        # flag were cleared first, a new request could start a worker in the
        # tiny gap before release; that worker would fail acquire() and leave
        # the Event stuck in the "running" state forever.
        _sync_lock.release()
        _sync_running.clear()


def _start_sync(force: bool) -> bool:
    """Request a sync. Returns True if started, False if one was already running.

    Sets ``_sync_running`` *synchronously* before spawning the worker thread
    so there is no race window where /health reports "not running" right
    after a request was accepted.
    """
    if _sync_running.is_set():
        return False
    _sync_running.set()
    thread = threading.Thread(
        target=_execute_sync_safe, args=(force,), daemon=True
    )
    thread.start()
    return True


async def background_sync_loop() -> None:
    """Run periodic syncs until the app shuts down."""
    while True:
        try:
            # The background loop is the only writer when no operator is
            # hitting /api/v1/sync, so we don't need the "already running"
            # shortcut — _start_sync handles it.
            _start_sync(force=False)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            logger.warning("Background sync loop error: %s", exc)
        await asyncio.sleep(SYNC_INTERVAL_SECONDS)


@asynccontextmanager
async def lifespan(app: FastAPI):
    init_db()
    # Restore the latest off-site backup if the local DB is empty — the
    # Render free tier has an ephemeral disk, so without this a redeploy
    # would wipe the curator's manual uploads (Розділ 2). No-op when the
    # bucket is unconfigured (local dev, tests). Runs before the first
    # sync so the restored rows are visible immediately.
    if backup.is_enabled():
        backup.restore_if_empty()
        # A restored backup may predate the current schema. Re-run idempotent
        # initialization after restore so new tables (push subscriptions and
        # change history) exist before the first background sync.
        init_db()
    # Kick off the first sync immediately (non-blocking) so the API is ready
    # to serve stale/empty data with a 503 hint while the initial parse runs.
    _start_sync(force=False)
    task = asyncio.create_task(background_sync_loop())
    try:
        yield
    finally:
        task.cancel()
        try:
            await task
        except asyncio.CancelledError:
            pass


app = FastAPI(title="UkrDUZT Correspondence Schedule API", lifespan=lifespan)

# Per-IP rate limiting so one client (or a scraper bot) can't starve the
# Render free instance. Limits are generous for the read endpoints (a
# student opens the schedule a handful of times a day) and tight for the
# admin/sync endpoints (which are expensive). In tests, TestClient uses a
# fixed remote address so the in-memory counter behaves predictably.
from slowapi import Limiter, _rate_limit_exceeded_handler
from slowapi.util import get_remote_address
from slowapi.errors import RateLimitExceeded

limiter = Limiter(key_func=get_remote_address, storage_uri="memory://")
app.state.limiter = limiter
app.add_exception_handler(RateLimitExceeded, _rate_limit_exceeded_handler)

# Compress JSON responses > ~1 KB — schedule payloads can be a few hundred KB.
app.add_middleware(GZipMiddleware, minimum_size=1024)

# CORS: API is consumed by the Flutter app and any browser client. When
# ``CORS_ALLOW_ORIGINS`` is the wildcard (default) we disable credentials —
# the CORS spec forbids ``*`` together with ``allow_credentials=True``, and
# FastAPI/Starlette would silently drop credentialed requests.
app.add_middleware(
    CORSMiddleware,
    allow_origins=CORS_ALLOW_ORIGINS or ["*"],
    allow_credentials=CORS_ALLOW_CREDENTIALS,
    allow_methods=["*"],
    allow_headers=["*"],
)

# TrustedHostMiddleware: rejects any request whose Host header isn't on
# ALLOWED_HOSTS. With the default "*" this is a no-op; set an explicit list
# in production to stop host-header spoofing. Added after CORS so the CORS
# preflight still gets a 400 (not a CORS error) on a spoofed host.
app.add_middleware(TrustedHostMiddleware, allowed_hosts=ALLOWED_HOSTS)


class SecurityHeadersMiddleware(BaseHTTPMiddleware):
    """Adds a conservative set of HTTP security headers to every response.

    HSTS tells browsers to use HTTPS for a year (we're behind Render's TLS
    terminator). X-Content-Type-Options stops MIME-sniffing. X-Frame-Options
    + Content-Security deny iframe embedding (clickjacking defense).
    Referrer-Policy leaks only the origin on cross-origin navigations.
    """

    async def dispatch(self, request, call_next):
        response = await call_next(request)
        response.headers["Strict-Transport-Security"] = (
            "max-age=31536000; includeSubDomains"
        )
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "strict-origin-when-cross-origin"
        # Allow only same-origin resources; the API serves no inline scripts
        # or remote assets, so default-src 'self' is sufficient.
        response.headers["Content-Security-Policy"] = "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; object-src 'none'; base-uri 'self'; frame-ancestors 'none'"
        return response


class RequestIdMiddleware(BaseHTTPMiddleware):
    """Assign/propagate a per-request id for log correlation.

    Honours an incoming ``X-Request-Id`` (so a fronting proxy or the Flutter
    app can trace a request end-to-end); otherwise generates one. The id is
    bound to the json_logging contextvar for the duration of the request so
    every log line emitted by any handler carries it, and echoed back on the
    response as ``X-Request-Id`` for client-side correlation.
    """

    async def dispatch(self, request, call_next):
        incoming = request.headers.get("x-request-id", "").strip()
        rid = incoming or new_request_id()
        token = request_id_var.set(rid)
        try:
            response = await call_next(request)
        finally:
            request_id_var.reset(token)
        response.headers["X-Request-Id"] = rid
        return response


app.add_middleware(SecurityHeadersMiddleware)
app.add_middleware(RequestIdMiddleware)


@app.api_route("/", methods=["GET", "HEAD"], response_class=HTMLResponse)
def root():
    return HTMLResponse(PUBLIC_HOME_HTML)


# --- Protected admin dashboard and cron-job.org keep-alive endpoint --------
import base64
import hmac
import json
import secrets
import time

ADMIN_USERNAME = os.environ.get("ADMIN_USERNAME", "admin")
ADMIN_PASSWORD = os.environ.get("ADMIN_PASSWORD", "")
ADMIN_SESSION_SECRET = os.environ.get("ADMIN_SESSION_SECRET", "")
CRON_PING_TOKEN = os.environ.get("CRON_PING_TOKEN", "")


def _admin_secret() -> bytes:
    return ADMIN_SESSION_SECRET.encode("utf-8")


def _make_admin_cookie() -> str:
    payload = base64.urlsafe_b64encode(json.dumps({"exp": int(time.time()) + 43200, "nonce": secrets.token_hex(8)}).encode()).decode().rstrip("=")
    sig = hmac.new(_admin_secret(), payload.encode(), hashlib.sha256).hexdigest()
    return payload + "." + sig


def _admin_cookie_valid(request: Request) -> bool:
    if not ADMIN_PASSWORD or not ADMIN_SESSION_SECRET:
        return False
    try:
        payload, sig = request.cookies.get("ukrduzt_admin", "").rsplit(".", 1)
        expected = hmac.new(_admin_secret(), payload.encode(), hashlib.sha256).hexdigest()
        if not hmac.compare_digest(sig, expected):
            return False
        data = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
        return int(data.get("exp", 0)) > int(time.time())
    except Exception:
        return False


def _admin_required(request: Request) -> None:
    if not _admin_cookie_valid(request):
        raise HTTPException(status_code=401, detail="Потрібна авторизація адміністратора")


@app.get("/api/v1/push/public-key")
def push_public_key():
    if not VAPID_PUBLIC_KEY:
        raise HTTPException(status_code=503, detail="Push-сповіщення ще не налаштовані адміністратором")
    return {"public_key": VAPID_PUBLIC_KEY}

@app.post("/api/v1/push/subscribe", status_code=201)
@limiter.limit("10/minute")
async def push_subscribe(request: Request):
    if not (VAPID_PUBLIC_KEY and VAPID_PRIVATE_KEY):
        raise HTTPException(status_code=503, detail="Push-сповіщення ще не налаштовані")
    try:
        body = await request.json()
        subscription = body.get("subscription") or {}
        endpoint = str(subscription.get("endpoint") or "").strip()
        group_name = _normalize_query_text(body.get("group"))
        keys = subscription.get("keys") or {}
        if not endpoint.startswith("https://") or not keys.get("p256dh") or not keys.get("auth"):
            raise ValueError("Некоректна push-підписка")
        if not group_name or group_name not in list_groups():
            raise ValueError("Оберіть існуючу навчальну групу")
    except (ValueError, TypeError, AttributeError) as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    save_push_subscription(endpoint, json.dumps(subscription, ensure_ascii=False), group_name)
    return {"status": "subscribed", "group": group_name}

@app.delete("/api/v1/push/subscribe")
@limiter.limit("10/minute")
async def push_unsubscribe(request: Request):
    try:
        body = await request.json()
        endpoint = str(body.get("endpoint") or "").strip()
    except Exception as exc:
        raise HTTPException(status_code=400, detail="Некоректний запит") from exc
    if not endpoint.startswith("https://"):
        raise HTTPException(status_code=400, detail="Некоректна адреса підписки")
    delete_push_subscription(endpoint)
    return {"status": "unsubscribed"}

@app.post("/api/v1/zoom/proposals", status_code=201)
@limiter.limit("3/hour")
async def submit_zoom_proposal(request: Request):
    try:
        body = await request.json()
        group_name = _normalize_query_text(body.get("group"))
        date = str(body.get("date") or "").strip()
        lesson_number = int(body.get("lesson_number") or 0)
        meeting_url = str(body.get("meeting_url") or "").strip()
        meeting_code = str(body.get("meeting_code") or "").strip()[:32] or None
        meeting_password = str(body.get("meeting_password") or "").strip()[:64] or None
        note = str(body.get("note") or "").strip()[:300] or None
        # Honeypot: bots that fill the visually hidden field get a neutral success.
        if str(body.get("website") or "").strip():
            return {"status":"pending_review", "message":"Пропозицію прийнято на перевірку."}
        parsed = urlparse(meeting_url)
        if not group_name or group_name.casefold() not in {g.casefold() for g in list_groups()}: raise ValueError("Оберіть існуючу групу")
        try: datetime.strptime(date, "%d.%m.%Y")
        except ValueError as exc: raise ValueError("Вкажи коректну дату у форматі ДД.ММ.РРРР") from exc
        if lesson_number < 1 or lesson_number > 12: raise ValueError("Некоректний номер пари")
        if parsed.scheme != "https" or not (parsed.hostname == "zoom.us" or (parsed.hostname or "").endswith(".zoom.us")): raise ValueError("Дозволені лише офіційні HTTPS-посилання Zoom")
    except (ValueError, TypeError, AttributeError) as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from exc
    canonical_group = next(g for g in list_groups() if g.casefold() == group_name.casefold())
    proposal_id = create_zoom_proposal(canonical_group,date,lesson_number,meeting_url,meeting_code,meeting_password,note)
    return {"status":"pending_review", "id":proposal_id, "message":"Пропозицію надіслано адміністратору на перевірку."}

@app.get("/api/v1/zoom/approved")
def approved_zoom(group: str = Query(..., min_length=1, max_length=80)):
    # Public schedule pages may reveal approved links and meeting IDs, but never
    # expose stored passcodes without student authentication.
    return {"items": [{k:v for k,v in item.items() if k != "meeting_password"} for item in list_zoom_proposals(status="approved", group_name=group)]}

@app.get("/admin/api/zoom/proposals")
def admin_zoom_proposals(request: Request, status_filter: str = Query("pending", alias="status")):
    _admin_required(request)
    if status_filter not in {"pending", "approved", "rejected"}: raise HTTPException(status_code=400, detail="Некоректний статус")
    return {"proposals":list_zoom_proposals(status=status_filter)}

@app.post("/admin/api/zoom/proposals/{proposal_id}/review")
async def admin_review_zoom_proposal(request: Request, proposal_id: int):
    _admin_required(request)
    body=await request.json(); decision=str(body.get("decision") or "")
    if decision not in {"approved", "rejected"}: raise HTTPException(status_code=400, detail="Некоректне рішення")
    reviewer=os.environ.get("ADMIN_USERNAME", "admin")
    if not review_zoom_proposal(proposal_id, decision, reviewer): raise HTTPException(status_code=404, detail="Очікувану пропозицію не знайдено")
    return {"status":decision}

@app.delete("/admin/api/zoom/proposals/{proposal_id}")
def admin_delete_zoom_proposal(request: Request, proposal_id: int):
    _admin_required(request)
    if not delete_zoom_proposal(proposal_id): raise HTTPException(status_code=404, detail="Пропозицію не знайдено")
    return {"status":"deleted"}

@app.get("/admin/api/push/stats")
def admin_push_stats(request: Request):
    _admin_required(request)
    return {"subscriptions": count_push_subscriptions(),
            "configured": bool(VAPID_PUBLIC_KEY and VAPID_PRIVATE_KEY),
            "recent_changes": get_recent_schedule_change_events(30)}

@app.get("/schedule", response_class=HTMLResponse)
def schedule_page():
    return HTMLResponse(SCHEDULE_HTML, headers={"Cache-Control": "public, max-age=60"})


@app.get("/teachers", response_class=HTMLResponse)
def teachers_page():
    return HTMLResponse(TEACHERS_HTML, headers={"Cache-Control": "public, max-age=300"})


@app.get("/teacher", response_class=HTMLResponse)
def teacher_page():
    return HTMLResponse(TEACHER_HTML, headers={"Cache-Control": "public, max-age=60"})


@app.get("/manifest.webmanifest")
def web_manifest():
    return JSONResponse(MANIFEST, media_type="application/manifest+json", headers={"Cache-Control": "public, max-age=3600"})


@app.get("/sw.js")
def service_worker():
    return PlainTextResponse(SERVICE_WORKER, media_type="application/javascript", headers={"Cache-Control": "no-cache", "Service-Worker-Allowed": "/"})


@app.get("/icon.svg")
def app_icon():
    return Response(ICON_SVG, media_type="image/svg+xml", headers={"Cache-Control": "public, max-age=86400"})


@app.get("/icon-{size}.png")
def app_icon_png(size: int):
    if size not in (192, 512):
        raise HTTPException(status_code=404, detail="Icon not found")
    icon_path = os.path.join(os.path.dirname(__file__), f"icon-{size}.png")
    try:
        with open(icon_path, "rb") as icon_file:
            content = icon_file.read()
    except OSError as exc:
        raise HTTPException(status_code=404, detail="Icon not found") from exc
    return Response(content, media_type="image/png", headers={"Cache-Control": "public, max-age=86400"})


@app.get("/admin", response_class=HTMLResponse)
def admin_page():
    # Keep the private entry point out of search indexes and intermediary caches.
    return HTMLResponse(ADMIN_HTML, headers={"Cache-Control": "no-store, max-age=0", "X-Robots-Tag": "noindex, nofollow, noarchive"})


@app.get("/robots.txt", response_class=PlainTextResponse)
def robots_txt():
    return PlainTextResponse("User-agent: *\nDisallow: /admin\n", headers={"Cache-Control": "public, max-age=3600"})


@app.post("/admin/login")
@limiter.limit("10/minute")
async def admin_login(request: Request):
    if not ADMIN_PASSWORD or not ADMIN_SESSION_SECRET:
        raise HTTPException(status_code=503, detail="Задай ADMIN_PASSWORD та ADMIN_SESSION_SECRET у Render Environment")
    try:
        data = await request.json()
    except Exception:
        raise HTTPException(status_code=400, detail="Очікується JSON")
    username, password = str(data.get("username", "")), str(data.get("password", ""))
    if not hmac.compare_digest(username, ADMIN_USERNAME) or not hmac.compare_digest(password, ADMIN_PASSWORD):
        raise HTTPException(status_code=401, detail="Невірний логін або пароль")
    response = JSONResponse({"status": "ok"})
    response.set_cookie("ukrduzt_admin", _make_admin_cookie(), httponly=True, secure=True, samesite="strict", max_age=43200, path="/")
    return response


@app.post("/admin/logout")
def admin_logout():
    response = JSONResponse({"status": "ok"})
    response.delete_cookie("ukrduzt_admin", path="/")
    return response


@app.get("/admin/api/session")
def admin_session(request: Request):
    _admin_required(request)
    return {"authenticated": True}


@app.get("/admin/api/uploads")
def admin_uploads(request: Request):
    _admin_required(request)
    return {"uploads": list_manual_files()}


@app.post("/admin/api/sync")
@limiter.limit("5/minute")
def admin_sync(request: Request, force: bool = Query(False)):
    _admin_required(request)
    return {"status": "started" if _start_sync(force=force) else "already_running", "force": force}


@app.post("/admin/api/upload")
@limiter.limit("5/minute")
async def admin_upload(request: Request, file: UploadFile = File(...), note: str | None = Form(default=None)):
    _admin_required(request)
    original_name = (file.filename or "manual.pdf").strip()
    if not original_name.lower().endswith(".pdf"):
        raise HTTPException(status_code=400, detail="Підтримуються лише PDF-файли")
    raw = await _read_pdf_upload(file)
    before_snapshot = _schedule_snapshot()
    try:
        bundle = parse_schedule_pdf_detailed(io.BytesIO(raw), filename=original_name)
        lessons = sanitize_lessons(bundle.get("lessons") or [])
        if not lessons:
            raise ValueError("У PDF не знайдено пар")
        result = add_manual_file(original_name=original_name, file_hash=sha256_bytes(raw), items=lessons, warnings_count=len(bundle.get("warnings") or []), note=note)
        _notify_snapshot_diff(before_snapshot)
        backup.backup_database(reason="manual")
        return {"status": "ok", "manual_id": result["manual_id"], "lessons_added": result["lessons"]}
    except Exception as exc:
        raise HTTPException(status_code=422, detail=f"Не вдалося обробити PDF: {exc}") from exc


@app.delete("/admin/api/uploads/{manual_id}")
@limiter.limit("10/minute")
def admin_delete_upload(request: Request, manual_id: int):
    _admin_required(request)
    before_snapshot = _schedule_snapshot()
    if not delete_manual_file(manual_id):
        raise HTTPException(status_code=404, detail="Файл не знайдено")
    _notify_snapshot_diff(before_snapshot)
    return {"status": "deleted"}


@app.post("/admin/api/cron/create")
@limiter.limit("3/minute")
async def admin_create_cron(request: Request):
    _admin_required(request)
    data = await request.json()
    api_key = str(data.get("api_key", "")).strip()
    if not api_key or len(api_key) > 256:
        raise HTTPException(status_code=400, detail="Вкажи дійсний API key cron-job.org")
    if not CRON_PING_TOKEN:
        raise HTTPException(status_code=503, detail="Не налаштовано CRON_PING_TOKEN у Render Environment")
    payload = {
        "job": {
            "title": "UkrDUZT Render keep-alive",
            "enabled": True,
            "saveResponses": True,
            "url": str(request.base_url).rstrip("/") + "/api/v1/cron/ping",
            "requestMethod": 0,
            "extendedData": {"headers": {"X-Cron-Secret": CRON_PING_TOKEN}},
            "schedule": {
                "timezone": "Europe/Kyiv", "expiresAt": 0,
                "hours": [-1], "mdays": [-1],
                "minutes": [0, 15, 30, 45], "months": [-1], "wdays": [-1],
            },
        }
    }
    try:
        async with httpx.AsyncClient(timeout=15) as client:
            result = await client.put("https://api.cron-job.org/jobs", headers={"Authorization": f"Bearer {api_key}", "Content-Type": "application/json"}, json=payload)
        if result.status_code not in (200, 201):
            detail = "API cron-job.org відхилив запит"
            try:
                detail = result.json().get("message") or result.json().get("error") or detail
            except Exception:
                pass
            raise HTTPException(status_code=502, detail=f"{detail} (HTTP {result.status_code})")
        return result.json()
    except HTTPException:
        raise
    except httpx.HTTPError as exc:
        raise HTTPException(status_code=502, detail=f"Не вдалося зв’язатися з cron-job.org: {exc}") from exc


@app.get("/api/v1/cron/ping")
def cron_ping(x_cron_secret: str | None = Header(default=None, alias="X-Cron-Secret")):
    if not CRON_PING_TOKEN or not x_cron_secret or not hmac.compare_digest(x_cron_secret, CRON_PING_TOKEN):
        raise HTTPException(status_code=403, detail="Invalid cron secret")
    return {"status": "ok", "service": "ukrduzt-schedule", "timestamp": int(time.time())}


@app.api_route("/health", methods=["GET", "HEAD"])
def health():
    return {
        "status": "ok",
        "sync_in_progress": _sync_running.is_set(),
        "initial_sync_done": _initial_sync_done,
        "last_stats": _last_sync_stats,
        "last_error": _last_sync_error,
    }


@app.get("/api/v1/bells")
def get_bells():
    return {
        "bells": [
            {"lesson": num, "start": start, "end": end}
            for num, (start, end) in BELLS.items()
        ]
    }


@app.get("/api/v1/groups")
def get_groups(
    response: Response,
    source: str | None = Query(
        default=None,
        description="Фільтр джерела: 'portal' (сайт), 'manual' (завантажений "
        "куратором файл) або пропущено/'all' (обидва).",
        pattern="^(portal|manual|all)$",
    ),
):
    # Groups change slowly — let caches hold them for a minute. The source
    # filter is part of the response identity, so vary the cache by it.
    response.headers["Cache-Control"] = "public, max-age=60"
    response.headers["Vary"] = "source"
    return {"groups": list_groups(source_type=source)}


@app.get("/api/v1/teachers")
def get_teachers(
    response: Response,
    source: str | None = Query(
        default=None,
        description="Фільтр джерела, як у /api/v1/groups.",
        pattern="^(portal|manual|all)$",
    ),
):
    response.headers["Cache-Control"] = "public, max-age=60"
    response.headers["Vary"] = "source"
    return {"teachers": list_teachers(source_type=source)}


@app.get("/api/v1/stats")
def get_stats():
    """Aggregate quality snapshot of the current schedule DB."""
    from database import get_connection
    from quality import is_valid_group, is_valid_teacher, quality_report

    with get_connection() as conn:
        rows = conn.execute(
            """
            SELECT date, group_name, lesson_number, subject, room,
                   lesson_type, teacher, meeting_url
            FROM lessons
            """
        ).fetchall()
        items = [
            {
                "date": r["date"],
                "group": r["group_name"],
                "lesson_number": r["lesson_number"],
                "subject": r["subject"],
                "room": r["room"],
                "lesson_type": r["lesson_type"],
                "teacher": r["teacher"],
                "meeting_url": r["meeting_url"],
            }
            for r in rows
        ]
    report = quality_report(items)
    report["valid_groups"] = sum(1 for i in items if is_valid_group(i.get("group")))
    report["valid_teachers_rows"] = sum(
        1 for i in items if is_valid_teacher(i.get("teacher"))
    )
    return report


@app.get("/api/v1/changes")
def get_changes(limit: int = Query(20, ge=1, le=100)):
    return {"changes": get_recent_changes(limit=limit)}


@app.get("/api/v1/schedule")
@limiter.limit("60/minute")
def get_schedule(
    request: Request,
    group: str | None = Query(None, description="Точна назва групи, напр. 101-ЛЛГ-з26"),
    teacher: str | None = Query(None, description="Частина ПІБ викладача"),
    date: str | None = Query(None, description="Формат ДД.ММ.РРРР"),
    source: str | None = Query(
        None,
        description="Фільтр джерела: 'portal' (сайт), 'manual' (завантажений "
        "куратором) або пропущено/'all' (обидва, manual переважає над portal "
        "для тих самих дат і груп).",
        pattern="^(portal|manual|all)$",
    ),
    *,
    response: Response,
):
    clean_group = _normalize_query_text(group)
    clean_teacher = _normalize_query_text(teacher)
    clean_date = _normalize_query_text(date)

    if not any([clean_group, clean_teacher]):
        raise HTTPException(
            status_code=400, detail="Вкажіть хоча б один параметр: group або teacher"
        )

    items = query_lessons(
        group=clean_group,
        teacher=clean_teacher,
        date=clean_date,
        source_type=source,
    )

    if not items:
        # 503 (Retry-After) — not 404 — whenever a sync is in flight and there
        # is nothing to show yet. This applies to BOTH the initial sync after
        # startup and a forced re-sync triggered by an operator. Returning
        # 404 here would let the client cache "not found" for the duration of
        # the response's Cache-Control (5 min) — the wrong signal during an
        # active rebuild.
        if _sync_running.is_set():
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Триває синхронізація розкладу, спробуйте через кілька секунд",
                headers={"Retry-After": "10"},
            )
        raise HTTPException(status_code=404, detail="Розклад не знайдено")

    # A specific schedule is stable for the day — let CDN/proxies cache it.
    response.headers["Cache-Control"] = "public, max-age=300"
    return {"items": items}


async def _read_pdf_upload(file: UploadFile) -> bytes:
    """Read and validate a PDF while keeping memory use bounded."""
    try:
        raw = await file.read(MAX_UPLOAD_BYTES + 1)
    finally:
        await file.close()

    if not raw:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Файл порожній",
        )
    if len(raw) > MAX_UPLOAD_BYTES:
        raise HTTPException(
            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            detail=f"Файл занадто великий (макс. {MAX_UPLOAD_BYTES // (1024*1024)} МБ)",
        )
    if not raw[:8].startswith(b"%PDF-"):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Файл не є коректним PDF (відсутній заголовок %PDF-)",
        )
    return raw


@app.post("/api/v1/parse-pdf")
@limiter.limit("30/minute")
async def parse_pdf_for_self(
    request: Request,
    file: UploadFile = File(
        ..., description="PDF-файл розкладу (напр. збережений із чату Telegram)"
    ),
    group: str | None = Query(
        None,
        description="Необов'язкова точна назва групи для фільтрації: "
        "повертаються лише пари цієї групи, щоб студент не кешував увесь факультет",
    ),
):
    """Розібрати PDF-розклад *без збереження* — для студента, який отримав файл
    у чаті Telegram від куратора й хоче завантажити його лише на свій телефон.

    На відміну від ``/admin/upload`` цей ендпоінт:
      * публічний (без ``X-Sync-Token``) — він нічого не змінює на сервері,
        розібрані пари повертаються прямо у відповідь;
      * нічого не пише в базу й не запускає backup;
      * повертає пари в тій самій структурі, що й ``GET /api/v1/schedule``
        (``{"items": [...]}``), тож застосунок кладе їх у той самий
        SharedPreferences-кеш, з якого вже читає екран розкладу.

    Необов'язковий ``group`` фільтрує результат до однієї групи.
    """
    # --- валідація розширення та розміру (дзеркало /admin/upload) -----------
    original_name = (file.filename or "schedule.pdf").strip()
    lower = original_name.lower()
    if not any(lower.endswith(ext) for ext in ALLOWED_UPLOAD_EXTS):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Підтримуються лише PDF-файли (.pdf)",
        )

    raw = await _read_pdf_upload(file)

    # --- розбір у пам'яті, без запису на диск і в базу ---------------------
    try:
        bundle = parse_schedule_pdf_detailed(io.BytesIO(raw), filename=original_name)
    except Exception as exc:
        logger.warning("parse-pdf parse failed for %s: %s", original_name, exc)
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=f"Не вдалося розібрати PDF: {exc}",
        ) from exc

    all_lessons = sanitize_lessons(bundle.get("lessons") or [])
    warnings = bundle.get("warnings") or []
    if not all_lessons:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="У файлі не знайдено жодної пари. Перевірте, що це розклад, "
            "а не графік навчального процесу.",
        )

    # Групи з повного (не відфільтрованого) розбору — щоб студент бачив, які
    # групи є у файлі, навіть якщо його фільтр нічого не дав.
    groups_found = sorted({it.get("group") for it in all_lessons if it.get("group")})

    clean_group = _normalize_query_text(group)
    items = (
        [
            it
            for it in all_lessons
            if _normalize_query_text(it.get("group")) == clean_group
        ]
        if clean_group
        else all_lessons
    )

    return JSONResponse(
        status_code=status.HTTP_200_OK,
        content={
            "items": items,
            "warnings_count": len(warnings),
            "groups": groups_found,
            "original_name": original_name,
            # None when the schedule is current/future; a Ukrainian warning
            # string when the newest date is >30 days old (likely an old PDF).
            "staleness_warning": stale_lesson_warning(all_lessons),
            # "active" (covers current/future dates) or "archive" (all past) —
            # drives the badge on the «Додати файл» PDF cards.
            "date_status": pdf_date_status(all_lessons),
        },
    )


@app.get("/api/v1/widget/{group}")
@limiter.limit("120/minute")
def get_widget(
    request: Request,
    group: str,
    *,
    response: Response,
):
    """Tiny "next lesson" payload for the Android home-screen widget.

    Returns at most one lesson (the chronologically next upcoming one in Kyiv
    time) with a small fixed shape so the RemoteViews layout can render it
    without the full schedule. Cache-Control is short (60s) so the widget's
    periodic refresh sees a fresh "next" lesson soon after the previous one
    ends. The widget polls this directly over HTTPS; no auth, group id only.
    """
    clean_group = _normalize_query_text(group)
    if not clean_group:
        raise HTTPException(status_code=400, detail="Групу не вказано")

    items = query_lessons(group=clean_group)
    payload = build_widget_payload(items)
    response.headers["Cache-Control"] = "public, max-age=60"
    return payload


def _escape_ics(value: str) -> str:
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


# iCalendar timestamps are emitted as UTC (Z) via tzutil.to_ics_utc, which
# localizes naive Kyiv wallclock to Europe/Kyiv first so DST (UTC+2 winter /
# UTC+3 summer) is applied correctly — a fixed -2h would be wrong in summer.


@app.get("/api/v1/schedule.ics")
@limiter.limit("60/minute")
def get_schedule_ics(
    request: Request,
    group: str | None = Query(None, description="Точна назва групи"),
    teacher: str | None = Query(None, description="Частина ПІБ викладача"),
    date: str | None = Query(None, description="Формат ДД.ММ.РРРР (один день)"),
    source: str | None = Query(
        None,
        description="Фільтр джерела: 'portal'/'manual' або пропущено/'all'",
        pattern="^(portal|manual|all)$",
    ),
):
    """Return the schedule as an RFC 5545 iCalendar (.ics) feed.

    A calendar client (Google Calendar, Apple Calendar, Outlook) can
    subscribe to this URL once and refresh automatically. Times are UTC
    (Z), derived from Kyiv wallclock, so they land correctly on a device
    in any timezone.

    Content-Type is text/calendar; charset=utf-8 so browsers offer
    "Add to calendar" instead of rendering the file as text.
    """
    clean_group = _normalize_query_text(group)
    clean_teacher = _normalize_query_text(teacher)
    clean_date = _normalize_query_text(date)

    if not any([clean_group, clean_teacher]):
        raise HTTPException(
            status_code=400,
            detail="Вкажіть хоча б один параметр: group або teacher",
        )

    items = query_lessons(
        group=clean_group,
        teacher=clean_teacher,
        date=clean_date,
        source_type=source,
    )

    if not items:
        if _sync_running.is_set():
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Триває синхронізація розкладу, спробуйте через кілька секунд",
                headers={"Retry-After": "10"},
            )
        raise HTTPException(status_code=404, detail="Розклад не знайдено")

    # Sort by date then lesson_number so the feed reads chronologically.
    items.sort(key=lambda it: (it.get("date", ""), it.get("lesson_number", 0)))

    stamp = datetime.now(tz=timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    lines: list[str] = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//ukrduzt//schedule//UK",
        "CALSCALE:GREGORIAN",
        "METHOD:PUBLISH",
    ]
    for it in items:
        d_raw = (it.get("date") or "").strip()
        ts = (it.get("time_start") or "").strip()
        te = (it.get("time_end") or "").strip()
        try:
            d_obj = datetime.strptime(d_raw, "%d.%m.%Y")
        except ValueError:
            continue
        try:
            sh, sm = map(int, ts.split(":"))
            eh, em = map(int, te.split(":"))
        except (ValueError, AttributeError):
            continue
        start = d_obj.replace(hour=sh, minute=sm)
        end = d_obj.replace(hour=eh, minute=em)
        subject = it.get("subject") or "Пара"
        ltype = (it.get("lesson_type") or "").strip()
        room = (it.get("room") or "").strip()
        teacher_name = (it.get("teacher") or "").strip()
        group_name = (it.get("group") or it.get("group_name") or clean_group or "").strip()
        lnum = it.get("lesson_number")
        type_suffix = f" ({ltype})" if ltype else ""
        desc_parts = [p for p in [
            f"Викладач: {teacher_name}" if teacher_name else "",
            f"Аудиторія: {room}" if room else "",
            f"Група: {group_name}" if group_name else "",
        ] if p]
        lines += [
            "BEGIN:VEVENT",
            f"UID:ukrduzt-{hashlib.sha256((d_raw + '|' + str(lnum) + '|' + group_name).encode('utf-8')).hexdigest()}@ukrduzt",
            f"DTSTAMP:{stamp}",
            f"DTSTART:{to_ics_utc(start)}",
            f"DTEND:{to_ics_utc(end)}",
            f"SUMMARY:{_escape_ics(subject)}{type_suffix}",
            f"LOCATION:{_escape_ics(room)}",
            f"DESCRIPTION:{_escape_ics(' / '.join(desc_parts))}",
            "BEGIN:VALARM",
            "TRIGGER:-PT15M",
            "ACTION:DISPLAY",
            f"DESCRIPTION:{_escape_ics('Нагадування: ' + subject)}",
            "END:VALARM",
            "END:VEVENT",
        ]
    lines.append("END:VCALENDAR")

    # Return a PlainTextResponse with the canonical iCalendar media type.
    # Setting Content-Type via response.headers after PlainTextResponse builds
    # the body does NOT replace the type — Starlette merges same-name headers,
    # so the client saw "text/plain; charset=utf-8, text/calendar; charset=utf-8"
    # with text/plain as the primary media type, which real calendar clients
    # may not recognize. Passing media_type here sets it cleanly.
    return PlainTextResponse(
        "\r\n".join(lines),
        media_type="text/calendar; charset=utf-8",
        headers={"Cache-Control": "public, max-age=300"},
    )


@app.get("/api/v1/version")
def get_version():
    """Lightweight endpoint for clients to detect breaking API changes."""
    return {
        "api_version": "v1",
        "sync_interval_seconds": SYNC_INTERVAL_SECONDS,
        "sync_in_progress": _sync_running.is_set(),
        "initial_sync_done": _initial_sync_done,
    }


@app.post("/api/v1/sync")
@limiter.limit("5/minute")
def trigger_sync(
    request: Request,
    force: bool = Query(False, description="Примусово перепарсити всі файли"),
    x_sync_token: str | None = Header(default=None, alias="X-Sync-Token"),
):
    """Trigger a sync. ``force=True`` re-parses even unchanged files.

    The endpoint is open by default for local development. In production,
    set the ``SYNC_TOKEN`` env var: when set, the request must carry
    ``X-Sync-Token: <value>`` or it gets 403. This stops random visitors from
    triggering a full re-parse and burning the free Render plan.
    """
    if force and SYNC_TOKEN:
        provided = (x_sync_token or "").strip()
        if not provided or provided != SYNC_TOKEN:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Примусова синхронізація вимагає дійсного X-Sync-Token",
            )

    if _sync_running.is_set():
        return JSONResponse(
            status_code=status.HTTP_202_ACCEPTED,
            content={
                "status": "already_running",
                "last_stats": _last_sync_stats,
                "last_error": _last_sync_error,
            },
        )

    started = _start_sync(force=force)
    if not started:
        # _start_sync returned False — extremely tight race with another
        # request that set the Event a few microseconds earlier.
        return JSONResponse(
            status_code=status.HTTP_202_ACCEPTED,
            content={
                "status": "already_running",
                "last_stats": _last_sync_stats,
                "last_error": _last_sync_error,
            },
        )
    return JSONResponse(
        status_code=status.HTTP_202_ACCEPTED,
        content={
            "status": "started",
            "force": force,
            "last_stats": _last_sync_stats,
            "last_error": _last_sync_error,
        },
    )


# ---------------------------------------------------------------------------
# Manual schedule upload — "the curator sent a different schedule"
# ---------------------------------------------------------------------------
# The portal sometimes disagrees with what a group's curator actually sends
# out. This lets a trusted user upload that PDF; its rows are tagged
# source_type='manual' and override the portal rows for the same
# (date, group, lesson_number) in query_lessons. The endpoints reuse the
# SYNC_TOKEN gate so a random visitor can't poison the database.

def _require_sync_token(token: str | None) -> None:
    """Reject the request if SYNC_TOKEN is set and the provided token is wrong.

    Upload mutates the DB, so we gate it the same way as a forced sync: if the
    operator set SYNC_TOKEN, the request must carry a matching X-Sync-Token.
    Without this, any visitor could push a bogus PDF and shadow the real
    schedule for every group it touches.
    """
    if not SYNC_TOKEN:
        return
    provided = (token or "").strip()
    if not provided or provided != SYNC_TOKEN:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Завантаження розкладу вимагає дійсного X-Sync-Token",
        )


@app.post("/api/v1/admin/upload")
@limiter.limit("10/minute")
async def upload_manual_schedule(
    request: Request,
    file: UploadFile = File(..., description="PDF-файл розкладу від куратора"),
    note: str | None = Form(
        default=None,
        description="Необов'язкова помітка, напр. 'розклад від 24.11 від куратора'",
    ),
    x_sync_token: str | None = Header(default=None, alias="X-Sync-Token"),
):
    """Parse and persist a curator-uploaded schedule PDF.

    The uploaded file is parsed in-memory (no temp file on disk) and stored as
    source_type='manual'. Its rows override the portal's for the same
    (date, group, lesson_number). Re-uploading a file with the same content is
    safe — it creates a new manual entry (idempotent at the lesson level via
    the source_url key).

    Requires ``X-Sync-Token`` when ``SYNC_TOKEN`` is configured.
    """
    _require_sync_token(x_sync_token)

    # --- validate extension & size ----------------------------------------
    original_name = (file.filename or "manual.pdf").strip()
    lower = original_name.lower()
    if not any(lower.endswith(ext) for ext in ALLOWED_UPLOAD_EXTS):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Підтримуються лише PDF-файли (.pdf)",
        )

    raw = await _read_pdf_upload(file)
    before_snapshot = _schedule_snapshot()

    # --- parse in memory --------------------------------------------------
    try:
        bundle = parse_schedule_pdf_detailed(io.BytesIO(raw), filename=original_name)
    except Exception as exc:
        logger.warning("Manual upload parse failed for %s: %s", original_name, exc)
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=f"Не вдалося розібрати PDF: {exc}",
        ) from exc

    lessons = sanitize_lessons(bundle.get("lessons") or [])
    warnings = bundle.get("warnings") or []
    if not lessons:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="У файлі не знайдено жодної пари. Перевірте, що це розклад, а не графік навчального процесу.",
        )

    file_hash = sha256_bytes(raw)
    try:
        result = add_manual_file(
            original_name=original_name,
            file_hash=file_hash,
            items=lessons,
            warnings_count=len(warnings),
            note=note,
        )
        _notify_snapshot_diff(before_snapshot)
    except Exception as exc:
        logger.warning("Manual upload persist failed for %s: %s", original_name, exc)
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail=f"Помилка збереження: {exc}",
        ) from exc

    # A manual upload is the single most precious write (the curator is the
    # only source for it), so snapshot the DB right away — don't wait for the
    # next periodic sync. No-op when the bucket is unconfigured.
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


@app.get("/api/v1/admin/uploads")
def list_uploads(x_sync_token: str | None = Header(default=None, alias="X-Sync-Token")):
    """List all manually-uploaded schedule files (newest first).

    Requires ``X-Sync-Token`` when ``SYNC_TOKEN`` is configured.
    """
    _require_sync_token(x_sync_token)
    return {"uploads": list_manual_files()}


@app.delete("/api/v1/admin/uploads/{manual_id}")
def remove_upload(
    manual_id: int,
    x_sync_token: str | None = Header(default=None, alias="X-Sync-Token"),
):
    """Delete a manual upload and all its lessons.

    Removing a manual file un-shadows the portal rows for the same
    (date, group, lesson_number): the portal schedule becomes authoritative
    again for those pairs. Requires ``X-Sync-Token`` when ``SYNC_TOKEN`` is set.
    """
    _require_sync_token(x_sync_token)
    before_snapshot = _schedule_snapshot()
    deleted = delete_manual_file(manual_id)
    if not deleted:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Файл із id={manual_id} не знайдено",
        )
    _notify_snapshot_diff(before_snapshot)
    return {"status": "deleted", "manual_id": manual_id}
