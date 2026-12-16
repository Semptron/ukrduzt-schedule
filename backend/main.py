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
import logging
import os
import threading
from contextlib import asynccontextmanager
from datetime import datetime, timezone

from tzutil import to_ics_utc, kyiv_now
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
from fastapi.responses import HTMLResponse, JSONResponse, PlainTextResponse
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
)
from parser import BELLS, parse_schedule_pdf_detailed
from quality import pdf_date_status, sanitize_lessons, stale_lesson_warning
import analytics
import backup
import root_page
import settings as settings_mod
from admin import router as admin_router
from json_logging import (
    configure_json_logging,
    new_request_id,
    request_id_var,
    with_request_id,
)
from scraper import run_sync, sha256_bytes
from widget_endpoint import build_widget_payload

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
# ISO-8601 (Kyiv) timestamp of the most recent sync *completion* — success or
# failure. Used by the landing page to show "оновлено 2 хв тому" and to compute
# the smart status (ok / degraded / error). None until the first sync finishes.
_last_sync_at: str | None = None

MAX_UPLOAD_BYTES = 20 * 1024 * 1024
ALLOWED_UPLOAD_EXTS = {".pdf"}


def _normalize_query_text(value: str | None) -> str | None:
    if not value:
        return None
    cleaned = " ".join(value.split()).strip()
    return cleaned or None


def _kyiv_now_iso() -> str:
    """Current time in Kyiv as an ISO-8601 string (e.g. 2026-12-15T15:30:00+02:00).

    Used for the landing page's "оновлено 2 хв тому" and smart-status staleness
    check. Centralised here so every caller stamps with the same timezone.
    """
    return kyiv_now().isoformat(timespec="seconds")


def _execute_sync_safe(force: bool = False) -> dict[str, Any] | None:
    """Run a sync under ``_sync_lock`` and update the shared stats.

    Returns the stats dict on success, or ``None`` on error. ``_sync_running``
    is *cleared* here (not by the caller) so that even the lifespan background
    loop and the manual trigger share one well-defined release point.
    """
    global _initial_sync_done, _last_sync_stats, _last_sync_error, _last_sync_at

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
            stats = run_sync(force=force)
            _last_sync_stats = stats
            _last_sync_error = None
            _last_sync_at = _kyiv_now_iso()
            _initial_sync_done = True
            logger.info(
                "Schedule sync finished: %s", stats,
                extra={"sync_stats": stats, "force": force},
            )
            return stats
    except Exception as exc:
        _last_sync_error = str(exc)
        _last_sync_at = _kyiv_now_iso()
        _initial_sync_done = True
        logger.warning(
            "Schedule sync error: %s", exc, exc_info=True,
            extra={"force": force},
        )
        return None
    finally:
        _sync_running.clear()
        _sync_lock.release()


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


# Analytics rollup runs once per day (not every sync interval). It folds the
# raw api_usage log into daily_group_stats and prunes old raw rows. Render's
# free tier restarts the process frequently enough that a 1-hour check is
# cheap and guarantees the rollup runs within an hour of midnight Kyiv time
# even if the instance was spun down at 00:00.
ANALYTICS_ROLLUP_INTERVAL_SECONDS = 3600


async def analytics_rollup_loop() -> None:
    """Daily rollup of the raw usage log into daily_group_stats."""
    while True:
        try:
            pruned = await asyncio.to_thread(analytics.rollup_daily)
            if pruned:
                logger.info("Analytics rollup pruned %d raw rows", pruned)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            logger.warning("Analytics rollup loop error: %s", exc)
        await asyncio.sleep(ANALYTICS_ROLLUP_INTERVAL_SECONDS)


@asynccontextmanager
async def lifespan(app: FastAPI):
    init_db()
    # Apply persisted admin overrides (sync interval, token, bells, portal URL,
    # workers) so a restart picks up what the operator changed in the panel.
    # No-op on first run when no override file exists yet.
    try:
        applied = settings_mod.apply_runtime_overrides()
        if applied:
            logger.info("Applied admin settings overrides: %s", applied)
    except Exception as exc:  # defensive — never block startup
        logger.warning("apply_runtime_overrides failed: %s", exc)
    # Restore the latest off-site backup if the local DB is empty — the
    # Render free tier has an ephemeral disk, so without this a redeploy
    # would wipe the curator's manual uploads (Розділ 2). No-op when the
    # bucket is unconfigured (local dev, tests). Runs before the first
    # sync so the restored rows are visible immediately.
    if backup.is_enabled():
        backup.restore_if_empty()
    # Kick off the first sync immediately (non-blocking) so the API is ready
    # to serve stale/empty data with a 503 hint while the initial parse runs.
    _start_sync(force=False)
    task = asyncio.create_task(background_sync_loop())
    # Analytics rollup: once a day fold the raw api_usage log into
    # daily_group_stats and prune rows older than 30 days. Runs in its own
    # task so a slow rollup can't delay the schedule sync. Best-effort: a
    # failure just means today's rollup happens tomorrow.
    analytics_task = asyncio.create_task(analytics_rollup_loop())
    try:
        yield
    finally:
        task.cancel()
        analytics_task.cancel()
        for t in (task, analytics_task):
            try:
                await t
            except asyncio.CancelledError:
                pass


app = FastAPI(title="UkrDUZT Correspondence Schedule API", lifespan=lifespan)

# Per-IP rate limiting so one client (or a scraper bot) can't starve the
# Render free instance. Limits are generous for the read endpoints (a
# student opens the schedule a handful of times a day) and tight for the
# admin/sync endpoints (which are expensive). In tests, TestClient uses a
# fixed remote address so the in-memory counter behaves predictably.
# The Limiter instance lives in ratelimit.py so admin.py can decorate its
# login route without a circular import on main.
from slowapi import _rate_limit_exceeded_handler
from slowapi.errors import RateLimitExceeded
from slowapi.middleware import SlowAPIMiddleware

from ratelimit import limiter

app.state.limiter = limiter
app.add_exception_handler(RateLimitExceeded, _rate_limit_exceeded_handler)
app.add_middleware(SlowAPIMiddleware)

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
        # The API serves no inline scripts or remote assets, so default-src
        # 'self' is sufficient for API responses. The admin panel (/admin) is a
        # single-page HTML+CSS+JS bundle with inline <style> and <script>; it's
        # behind session auth, so we relax CSP for that one path to allow
        # inline scripts/styles and same-origin fetch. Everything else stays
        # strict.
        if request.url.path in ("/admin", "/admin/"):
            response.headers["Content-Security-Policy"] = (
                "default-src 'self'; "
                "style-src 'self' 'unsafe-inline'; "
                "script-src 'self' 'unsafe-inline'; "
                "connect-src 'self'; "
                "img-src 'self' data:; "
                "font-src 'self' data:"
            )
        else:
            response.headers["Content-Security-Policy"] = "default-src 'self'"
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


class UsageAnalyticsMiddleware(BaseHTTPMiddleware):
    """Log schedule lookups so the admin can see who follows which group.

    One row per GET to /api/v1/schedule, /api/v1/widget/{group},
    /api/v1/schedule.ics — these are the only endpoints that mean "a student
    looked at a schedule". /health, /ping, /docs, /api/v1/groups are
    infrastructure and are NOT logged (cron-job.org pings would otherwise
    inflate the active-student count).

    The device id comes from the ``X-Device-Id`` header that the Flutter app
    sets (a UUID v4 generated once, stored in SharedPreferences). Without it we
    fall back to a UA+IP hash, marked "approximate" in the UI — never good
    behind a dorm's NAT, but better than nothing for legacy clients.

    Logging is fire-and-forget: a DB hiccup here must never break a student's
    schedule request, so log_request swallows its own errors.
    """

    async def dispatch(self, request, call_next):
        response = await call_next(request)
        try:
            path = request.url.path
            method = request.method
            # Mirror the query params as a plain dict for the group extractor.
            qp = {k: v for k, v in request.query_params.multi_items()}
            analytics.log_request(
                method=method,
                path=path,
                status=response.status_code,
                device_header=request.headers.get("x-device-id"),
                user_agent=request.headers.get("user-agent"),
                client_ip=request.client.host if request.client else None,
                query_params=qp,
            )
        except Exception as exc:  # pragma: no cover — never break the request
            logger.warning("usage analytics dispatch error: %s", exc)
        return response


app.add_middleware(SecurityHeadersMiddleware)
app.add_middleware(RequestIdMiddleware)
app.add_middleware(UsageAnalyticsMiddleware)


@app.api_route("/", methods=["GET", "HEAD"])
def root(request: Request):
    """Service landing page.

    Content-negotiated: browsers (Accept: text/html) get a responsive landing
    page with live stats and the endpoint reference; everything else (curl,
    API clients, uptime bots) gets the enriched JSON descriptor. No admin link
    either way — the admin panel is reached only by people who know its URL.

    Cached for 60s (the stats don't change faster) to spare the Render free
    instance from repeated bot pings re-computing the same aggregate.
    """
    payload = root_page.build_payload(
        stats=get_stats(),
        sync_error=_last_sync_error,
        last_sync_at=_last_sync_at,
        last_sync_stats=_last_sync_stats,
        sync_in_progress=_sync_running.is_set(),
        sync_interval=SYNC_INTERVAL_SECONDS,
        server_time_iso=_kyiv_now_iso(),
    )
    accept = request.headers.get("accept", "")
    # Browsers send "text/html" first; API clients send "*/*" or "application/json".
    wants_html = "text/html" in accept and "application/json" not in accept.split(",")[0]
    if wants_html:
        return HTMLResponse(
            content=root_page.render_html(payload),
            headers={"Cache-Control": "public, max-age=60"},
        )
    return JSONResponse(
        content=payload,
        headers={"Cache-Control": "public, max-age=60"},
    )


@app.api_route("/health", methods=["GET", "HEAD"])
def health():
    return {
        "status": "ok",
        "sync_in_progress": _sync_running.is_set(),
        "initial_sync_done": _initial_sync_done,
        "last_stats": _last_sync_stats,
        "last_error": _last_sync_error,
    }


@app.api_route("/ping", methods=["GET", "HEAD"])
def ping():
    """Lightest possible keep-alive endpoint for cron-job.org.

    Render's free web service spins down after ~15 minutes of inactivity and
    takes ~50s to cold-start on the next request. A 10-14 minute ping from
    console.cron-job.org keeps the instance warm so the Flutter app never hits
    a cold start. This route deliberately touches NO state — no DB read, no
    sync flag check, no logging side effect — so a ping costs essentially zero
    CPU and won't skew the rate-limiter or the JSON log volume. Use /health
    when you want the sync state; use /ping when you only want the instance to
    stay alive.
    """
    return Response(content=b'{"status":"ok"}', media_type="application/json")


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
        group_name = (it.get("group_name") or clean_group or "").strip()
        lnum = it.get("lesson_number")
        type_suffix = f" ({ltype})" if ltype else ""
        desc_parts = [p for p in [
            f"Викладач: {teacher_name}" if teacher_name else "",
            f"Аудиторія: {room}" if room else "",
            f"Група: {group_name}" if group_name else "",
        ] if p]
        lines += [
            "BEGIN:VEVENT",
            f"UID:ukrduzt-{d_raw}-{lnum}-{group_name}@ukrduzt",
            f"DTSTAMP:{stamp}",
            f"DTSTART:{to_ics_utc(start)}",
            f"DTEND:{to_ics_utc(end)}",
            f"SUMMARY:{_escape_ics(subject)}{type_suffix}",
            f"LOCATION:{_escape_ics(room)}",
            f"DESCRIPTION:{_escape_ics(' / '.join(desc_parts))}",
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
    deleted = delete_manual_file(manual_id)
    if not deleted:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Файл із id={manual_id} не знайдено",
        )
    return {"status": "deleted", "manual_id": manual_id}


# ---------------------------------------------------------------------------
# Admin panel (session-token authenticated UI)
# ---------------------------------------------------------------------------
# The HTML page itself is public (it's just a shell); the JS calls
# /api/v1/admin/login which is rate-limited and PBKDF2-checked. All other admin
# routes live in admin.router and require a valid session token.
#
# Rate limit on /login: 10/min per IP so a brute-force on the admin password
# can't progress faster than ~14k attempts/day (and PBKDF2 at 200k iterations
# makes each attempt ~100ms server-side, so 10/min is generous for a human).
import pathlib as _pathlib  # noqa: E402 — local import keeps top of file clean

_ADMIN_HTML_PATH = _pathlib.Path(__file__).parent / "static" / "admin.html"


@app.get("/admin", include_in_schema=False)
@app.get("/admin/", include_in_schema=False)
def admin_panel():
    """Serve the single-page admin UI. The page is static HTML+JS; all data
    flows through /api/v1/admin/* with session-token auth."""
    try:
        html = _ADMIN_HTML_PATH.read_text(encoding="utf-8")
    except OSError as exc:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail=f"Адмін-панель недоступна: {exc}",
        ) from exc
    return Response(content=html, media_type="text/html; charset=utf-8")


# The admin router (session-token authenticated UI + APIs) is defined in
# admin.py. Its /login route is rate-limited at 10/min via @limiter.limit
# in admin.py itself (using the shared limiter from ratelimit.py).
app.include_router(admin_router)
