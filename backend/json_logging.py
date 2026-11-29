"""Structured JSON logging for the backend.

Render's log sink ingests stdout lines; a single JSON object per line lets a
log aggregator (Render Log Streams, Datadog, Loki, `jq`) filter by field
without regex parsing. The format is stable across loggers (uvicorn, scraper,
backend) so every line is machine-parseable.

Design
- ``configure_json_logging(level)`` replaces the root logger's handlers with a
  single StreamHandler whose formatter is ``JsonFormatter``. Call it once from
  main.py at import time, before uvicorn installs its own handlers (uvicorn
  propagates to root, so its records flow through here too).
- Extra fields passed via ``logger.info("...", extra={"group": x})`` land on
  the LogRecord as attributes; the formatter whitelists them (everything that
  isn't a built-in LogRecord attribute) so we don't leak internal fields.
- ``request_id`` is read from a contextvar set by ``RequestIdMiddleware`` so
  all log lines within one HTTP request share an id, and a log line from a
  background sync carries the sync's own id (set via ``with_request_id``).
- Falls back to the default ``logging.basicConfig`` style (the existing
  ``level=INFO`` line in main.py) when ``LOG_JSON=0`` — useful for local dev
  where a human wants readable lines, and for tests that assert on substrings
  of human-formatted logs.

Render log streams expect one JSON object per line with no trailing comma and
no embedded newlines. We ``json.dumps(..., ensure_ascii=False)`` so Cyrillic
group names stay readable (Render renders UTF-8), and ``separators`` to drop
whitespace.
"""

from __future__ import annotations

import contextvars
import logging
import os
import sys
import time
from typing import Any

# Set once per HTTP request (or per background sync) and read by JsonFormatter
# so every log line in that request carries the same id. contextvars are
# inherited by asyncio tasks, so an awaited sync started from a request keeps
# the request's id until the sync sets its own.
request_id_var: contextvars.ContextVar[str | None] = contextvars.ContextVar(
    "ukrduzt_request_id", default=None
)

# Built-in LogRecord attributes we don't want to leak into the JSON "extra"
# object. Anything else on the record (added via ``extra=``) is user data and
# goes through.
_RECORD_BUILTINS = frozenset(
    {
        "name", "msg", "args", "levelname", "levelno", "pathname", "filename",
        "module", "exc_info", "exc_text", "stack_info", "lineno", "funcName",
        "created", "msecs", "relativeCreated", "thread", "threadName",
        "processName", "process", "getMessage", "taskName",
    }
)


def _extra(record: logging.LogRecord) -> dict[str, Any]:
    """Pull user-supplied extra fields off the record, skipping built-ins."""
    return {
        key: value
        for key, value in record.__dict__.items()
        if key not in _RECORD_BUILTINS and not key.startswith("_")
    }


class JsonFormatter(logging.Formatter):
    """One JSON object per log line.

    Fields: ``ts`` (ISO-8601 UTC with milliseconds), ``level``, ``logger``,
    ``msg`` (the formatted message), ``request_id`` (if any), plus any extra
    fields passed to the log call. Exceptions are folded into ``exception``
    (type, message, traceback) so an aggregator can index them.
    """

    def format(self, record: logging.LogRecord) -> str:
        payload: dict[str, Any] = {
            "ts": time.strftime(
                "%Y-%m-%dT%H:%M:%S", time.gmtime(record.created)
            ) + f".{int(record.msecs):03d}Z",
            "level": record.levelname,
            "logger": record.name,
            "msg": record.getMessage(),
        }
        rid = request_id_var.get()
        if rid:
            payload["request_id"] = rid
        extra = _extra(record)
        if extra:
            payload["extra"] = extra
        if record.exc_info:
            etype, value, tb = record.exc_info
            payload["exception"] = {
                "type": getattr(etype, "__name__", str(etype)),
                "message": str(value),
                "traceback": self.formatException(record.exc_info),
            }
        return _dumps(payload)

    def formatException(self, exc_info) -> str:  # type: ignore[override]
        # Keep the traceback as a single \n-joined string so the JSON line
        # stays one line; the aggregator can split on \n if it wants.
        import traceback as tb_mod
        return "".join(tb_mod.format_exception(*exc_info))


def _dumps(payload: dict[str, Any]) -> str:
    import json

    return json.dumps(
        payload,
        ensure_ascii=False,
        separators=(",", ":"),
        default=str,
    )


def configure_json_logging(level: int = logging.INFO) -> bool:
    """Install the JSON formatter on the root logger.

    Returns True if JSON logging was enabled, False if disabled (the caller
    falls back to the existing ``basicConfig``). Disabled via ``LOG_JSON=0``.
    Idempotent: a second call is a no-op (doesn't stack handlers).
    """
    if os.environ.get("LOG_JSON", "1").strip() in ("0", "false", "no", ""):
        return False
    root = logging.getLogger()
    # Don't stack handlers if already configured.
    if any(getattr(h, "_ukrduzt_json", False) for h in root.handlers):
        root.setLevel(level)
        return True
    handler = logging.StreamHandler(sys.stdout)
    handler.setFormatter(JsonFormatter())
    handler._ukrduzt_json = True  # type: ignore[attr-defined]
    # Replace any prior handlers (basicConfig from main.py's import order) so
    # we don't get double-logged lines — once human, once JSON.
    for old in list(root.handlers):
        root.removeHandler(old)
    root.addHandler(handler)
    root.setLevel(level)
    return True


def with_request_id(rid: str | None):
    """Context manager / decorator helper to bind a request_id for a block.

    Usage in a background task: ``with with_request_id("sync-abc"): run_sync()``
    so all log lines during that sync share the id. Returns a context manager.
    """
    import contextlib

    @contextlib.contextmanager
    def _cm():
        token = request_id_var.set(rid)
        try:
            yield
        finally:
            request_id_var.reset(token)

    return _cm()


def new_request_id() -> str:
    """Generate a short, URL-safe id for a request/sync."""
    import uuid

    return uuid.uuid4().hex[:12]
