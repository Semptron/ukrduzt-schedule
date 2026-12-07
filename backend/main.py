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
from fastapi.responses import JSONResponse, PlainTextResponse
from slowapi import Limiter, _rate_limit_exceeded_handler
from slowapi.errors import RateLimitExceeded
from slowapi.util import get_remote_address
from starlette.middleware.base import BaseHTTPMiddleware
from starlette.middleware.trustedhost import TrustedHostMiddleware

import backup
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
from ics import build_vevent
from json_logging import (
    configure_json_logging,
    new_request_id,
    request_id_var,
    with_request_id,
)
from parser import BELLS, parse_schedule_pdf_detailed
from quality import pdf_date_status, sanitize_lessons, stale_lesson_warning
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
    ["*"]
    if _allowed_hosts_raw.strip() == "*"
    else [h.strip() for h in _allowed_hosts_raw.split(",") if h.strip()]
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


def _normalize_query_text(value: str | None) -> str | None:
    if not value:
        return None
    cleaned = " ".join(value.split()).strip()
    return cleaned or None


def _ics_sort_key(it: dict[str, Any]) -> tuple[int, int, int, int]:
    raw = (it.get("date") or "").strip()
    try:
        d, m, y = map(int, raw.split("."))
        date_tuple = (y, m, d)
    except Exception:
        date_tuple = (9999, 12, 31)
    try:
        lnum = int(it.get("lesson_number") or 0)
    except Exception:
        lnum = 0
    return (*date_tuple, lnum)


def _execute_sync_safe(force: bool = False) -> dict[str, Any] | None:
    """Run a sync under ``_sync_lock`` and update the shared stats.

    Returns the stats dict on success, or ``None`` on error. ``_sync_running``
    is *cleared* here (not by the caller) so that even the lifespan background
    loop and the manual trigger share one well-defined release point.
    """
    global _initial_sync_done, _last_sync_stats, _last_sync_error

    if not _sync_lock.acquire(blocking=False):
        return None

    try:
        with with_request_id(f"sync-{new_request_id()}"):
            stats = run_sync(force=force)
            _last_sync_stats = stats
            _last_sync_error = None
            _initial_sync_done = True
            logger.info(
                "Schedule sync finished: %s",
                stats,
                extra={"sync_stats": stats, "force": force},
            )
            return stats
    except Exception as exc:
        _last_sync_error = str(exc)
        _initial_sync_done = True
        logger.warning(
            "Schedule sync error: %s",
            exc,
            exc_info=True,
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
            _start_sync(force=False)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            logger.warning("Background sync loop error: %s", exc)
        await asyncio.sleep(SYNC_INTERVAL_SECONDS)


@asynccontextmanager
async def lifespan(app: FastAPI):
    init_db()
    if backup.is_enabled():
        backup.restore_if_empty()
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

limiter = Limiter(key_func=get_remote_address, storage_uri="memory://")
app.state.limiter = limiter
app.add_exception_handler(RateLimitExceeded, _rate_limit_exceeded_handler)

app.add_middleware(GZipMiddleware, minimum_size=1024)

app.add_middleware(
    CORSMiddleware,
    allow_origins=CORS_ALLOW_ORIGINS or ["*"],
    allow_credentials=CORS_ALLOW_CREDENTIALS,
    allow_methods=["*"],
    allow_headers=["*"],
)

app.add_middleware(TrustedHostMiddleware, allowed_hosts=ALLOWED_HOSTS)


class SecurityHeadersMiddleware(BaseHTTPMiddleware):
    """Adds a conservative set of HTTP security headers to every response."""

    async def dispatch(self, request, call_next):
        response = await call_next(request)
        response.headers["Strict-Transport-Security"] = (
            "max-age=31536000; includeSubDomains"
        )
        response.headers["X-Content-Type-Options"] = "nosniff"
        response.headers["X-Frame-Options"] = "DENY"
        response.headers["Referrer-Policy"] = "strict-origin-when-cross-origin"
        response.headers["Content-Security-Policy"] = "default-src 'self'"
        return response


class RequestIdMiddleware(BaseHTTPMiddleware):
    """Assign/propagate a per-request id for log correlation."""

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


@app.api_route("/", methods=["GET", "HEAD"])
def root():
    return {
        "service": "ukrduzt-schedule",
        "status": "ok",
        "docs": "/docs",
        "endpoints": [
            "/api/v1/groups",
            "/api/v1/teachers",
            "/api/v1/schedule",
            "/api/v1/stats",
            "/api/v1/changes",
            "/api/v1/sync",
            "/api/v1/bells",
            "/api/v1/version",
        ],
    }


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
        if _sync_running.is_set():
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Триває синхронізація розкладу, спробуйте через кілька секунд",
                headers={"Retry-After": "10"},
            )
        raise HTTPException(status_code=404, detail="Розклад не знайдено")

    response.headers["Cache-Control"] = "public, max-age=300"
    return {"items": items}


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
    """
    original_name = (file.filename or "schedule.pdf").strip()
    lower = original_name.lower()
    if not any(lower.endswith(ext) for ext in ALLOWED_UPLOAD_EXTS):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Підтримуються лише PDF-файли (.pdf)",
        )

    raw = await file.read()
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
        diagnostic = next(
            (w.get("reason") for w in warnings if not w.get("date")), None
        )
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=diagnostic
            or "У файлі не знайдено жодної пари. Перевірте, що це розклад, а не графік навчального процесу.",
        )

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
            "warnings": [w.get("reason") for w in warnings],
            "groups": groups_found,
            "original_name": original_name,
            "staleness_warning": stale_lesson_warning(all_lessons),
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
    """Tiny "next lesson" payload for the Android home-screen widget."""
    clean_group = _normalize_query_text(group)
    if not clean_group:
        raise HTTPException(status_code=400, detail="Групу не вказано")

    items = query_lessons(group=clean_group)
    payload = build_widget_payload(items)
    response.headers["Cache-Control"] = "public, max-age=60"
    return payload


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
    """Return the schedule as an RFC 5545 iCalendar (.ics) feed."""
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

    items.sort(key=_ics_sort_key)

    stamp = datetime.now(tz=timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    lines: list[str] = [
        "BEGIN:VCALENDAR",
        "VERSION:2.0",
        "PRODID:-//ukrduzt//schedule//UK",
        "CALSCALE:GREGORIAN",
        "METHOD:PUBLISH",
    ]
    for it in items:
        lines += build_vevent(it, clean_group=clean_group, stamp=stamp)
    lines.append("END:VCALENDAR")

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
    """Trigger a sync. ``force=True`` re-parses even unchanged files."""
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


MAX_UPLOAD_BYTES = 20 * 1024 * 1024  # 20 MB
ALLOWED_UPLOAD_EXTS = {".pdf"}


def _require_sync_token(token: str | None) -> None:
    """Reject the request if SYNC_TOKEN is set and the provided token is wrong."""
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
    """Parse and persist a curator-uploaded schedule PDF."""
    _require_sync_token(x_sync_token)

    original_name = (file.filename or "manual.pdf").strip()
    lower = original_name.lower()
    if not any(lower.endswith(ext) for ext in ALLOWED_UPLOAD_EXTS):
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Підтримуються лише PDF-файли (.pdf)",
        )

    raw = await file.read()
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
        diagnostic = next(
            (w.get("reason") for w in warnings if not w.get("date")), None
        )
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=diagnostic
            or "У файлі не знайдено жодної пари. Перевірте, що це розклад, а не графік навчального процесу.",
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

    backup.backup_database(reason="manual")

    return JSONResponse(
        status_code=status.HTTP_201_CREATED,
        content={
            "status": "ok",
            "manual_id": result["manual_id"],
            "source_url": result["source_url"],
            "lessons_added": result["lessons"],
            "warnings_count": len(warnings),
            "warnings": [w.get("reason") for w in warnings],
            "original_name": original_name,
            "note": note,
        },
    )


@app.get("/api/v1/admin/uploads")
def list_uploads(x_sync_token: str | None = Header(default=None, alias="X-Sync-Token")):
    """List all manually-uploaded schedule files (newest first)."""
    _require_sync_token(x_sync_token)
    return {"uploads": list_manual_files()}


@app.delete("/api/v1/admin/uploads/{manual_id}")
def remove_upload(
    manual_id: int,
    x_sync_token: str | None = Header(default=None, alias="X-Sync-Token"),
):
    """Delete a manual upload and all its lessons."""
    _require_sync_token(x_sync_token)
    deleted = delete_manual_file(manual_id)
    if not deleted:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail=f"Файл із id={manual_id} не знайдено",
        )
    return {"status": "deleted", "manual_id": manual_id}
