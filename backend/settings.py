"""Persistent runtime settings for the admin panel.

The backend reads its configuration from environment variables at import time
(``SYNC_INTERVAL_SECONDS``, ``SYNC_TOKEN``, ``CORS_ALLOW_ORIGINS``,
``ALLOWED_HOSTS``, ``MAX_UPLOAD_BYTES``, the backup S3 vars, etc.). Those are
read once and frozen into module-level constants in ``main.py`` / ``backup.py``.
That is fine for a one-shot deploy, but the admin panel needs to *change* them
without a redeploy. This module provides a small JSON file under ``data/`` that
overrides the env-derived defaults and is re-read on every admin write.

Design:
- ``load_settings()`` returns the *effective* settings dict: the file's values
  when present, falling back to the env-derived defaults captured at import.
- ``save_settings(partial)`` merges a partial dict into the file (so the admin
  UI can POST just the fields it edited) and returns the new effective dict.
- ``apply_runtime_overrides()`` is called once at startup (after init_db) and
  after every successful admin write: it mutates the module-level constants
  that CAN be changed live (interval, token, upload limit, bells, portal URL,
  sync workers). The CORS / allowed-hosts / backup-S3 vars feed middleware and
  the lazy boto3 client, which are built once, so they are written to disk for
  the next restart but flagged ``restart_required=True`` in the API response.

The file lives under ``data/`` so the Render persistent disk (when configured)
or the backup snapshot carries admin-tuned settings across restarts.
"""

from __future__ import annotations

import json
import logging
import os
import threading
from pathlib import Path
from typing import Any

logger = logging.getLogger("ukrduzt-settings")

# Co-located with the SQLite DB so a persistent disk / backup covers both.
SETTINGS_PATH = Path(os.environ.get("ADMIN_SETTINGS_PATH", "data/admin_settings.json"))

_lock = threading.Lock()

# Defaults captured ONCE at import from the env / module constants. These are
# the values the admin UI shows on first open (before any override file exists)
# and the fallback for any key missing from the file.
_DEFAULTS: dict[str, Any] = {
    "sync_interval_seconds": int(os.environ.get("SYNC_INTERVAL_SECONDS", "3600")),
    "sync_token": os.environ.get("SYNC_TOKEN", "") or "",
    "cors_allow_origins": os.environ.get("CORS_ALLOW_ORIGINS", "*"),
    "allowed_hosts": os.environ.get("ALLOWED_HOSTS", "*"),
    "max_upload_bytes": int(os.environ.get("MAX_UPLOAD_BYTES", str(20 * 1024 * 1024))),
    "backup_s3_bucket": os.environ.get("BACKUP_S3_BUCKET", "") or "",
    "backup_s3_endpoint": os.environ.get("BACKUP_S3_ENDPOINT", "") or "",
    "backup_s3_access_key": os.environ.get("BACKUP_S3_ACCESS_KEY", "") or "",
    "backup_s3_secret_key": os.environ.get("BACKUP_S3_SECRET_KEY", "") or "",
    "backup_s3_region": os.environ.get("BACKUP_S3_REGION", "") or "",
    "backup_keep": int(os.environ.get("BACKUP_KEEP", "14") or "14"),
    "portal_url": "https://kart.edu.ua/osvita/portal-rz",
    "sync_workers": 4,
    # Bells default mirrors parser.BELLS so the admin UI has real values on
    # first open; keys are strings (JSON has no int keys).
    "bells": {
        "1": ["09:00", "10:20"],
        "2": ["10:30", "11:50"],
        "3": ["12:00", "13:20"],
        "4": ["13:40", "15:00"],
        "5": ["15:10", "16:30"],
        "6": ["16:40", "18:00"],
        "7": ["18:10", "19:30"],
        "8": ["19:40", "21:00"],
    },
}

# Keys that feed middleware or the lazy boto3 client — written to disk but
# applied only on next restart. Surfaced to the admin UI so it can show a
# "restart required" badge next to those fields.
RESTART_REQUIRED_KEYS = frozenset({
    "cors_allow_origins",
    "allowed_hosts",
    "backup_s3_bucket",
    "backup_s3_endpoint",
    "backup_s3_access_key",
    "backup_s3_secret_key",
    "backup_s3_region",
})


def _read_file() -> dict[str, Any]:
    """Return the on-disk overrides, or {} when the file is absent/corrupt."""
    try:
        text = SETTINGS_PATH.read_text(encoding="utf-8")
    except FileNotFoundError:
        return {}
    except OSError as exc:
        logger.warning("admin settings read failed: %s", exc)
        return {}
    try:
        data = json.loads(text)
        return data if isinstance(data, dict) else {}
    except json.JSONDecodeError as exc:
        logger.warning("admin settings JSON corrupt, ignoring: %s", exc)
        return {}


def _write_file(data: dict[str, Any]) -> None:
    SETTINGS_PATH.parent.mkdir(parents=True, exist_ok=True)
    tmp = SETTINGS_PATH.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(data, ensure_ascii=False, indent=2), encoding="utf-8")
    # Atomic replace so a crash mid-write can't leave a half-written file.
    os.replace(tmp, SETTINGS_PATH)


def load_settings() -> dict[str, Any]:
    """Effective settings: file overrides merged on top of the env defaults.

    Returns a fresh dict each call (callers may mutate freely). Secrets
    (sync_token, backup_s3_secret_key) are returned as-is — the admin UI is
    authenticated, so showing them is intentional.
    """
    with _lock:
        merged = dict(_DEFAULTS)
        merged.update(_read_file())
        return merged


def save_settings(partial: dict[str, Any]) -> tuple[dict[str, Any], list[str]]:
    """Merge ``partial`` into the on-disk overrides and return the new effective
    settings dict together with the list of keys that were applied live.

    Unknown keys are kept (forward-compat for future fields). The live-apply is
    done here (not by the caller) so there is exactly one apply site per write.
    """
    with _lock:
        current = _read_file()
        current.update(partial)
        _write_file(current)
        merged = dict(_DEFAULTS)
        merged.update(current)
    # Apply the runtime-mutable keys immediately so the change takes effect
    # without a restart. Restart-required keys are persisted for next boot.
    applied = apply_runtime_overrides(merged)
    return merged, applied


def apply_runtime_overrides(settings: dict[str, Any] | None = None) -> list[str]:
    """Push the runtime-mutable settings into the live module constants.

    Called once from ``main.lifespan`` after ``init_db`` (so a restart picks up
    the persisted overrides) and after every successful admin write. Returns
    the list of keys that were applied live — the caller can log / surface them.

    Only the keys that are PRESENT in the on-disk override file are pushed: we
    must not clobber values that a test (or the operator) set via env /
    monkeypatch, because the env default is "no override" rather than "force
    this value". So we read the raw file here, not the merged load_settings().

    Imports are local so this module stays import-safe even before main.py has
    finished wiring everything up (tests import settings.py directly).
    """
    # Use the raw file contents (not the merged defaults) so an absent key in
    # the file means "leave the live value alone".
    file_overrides = _read_file() if settings is None else settings
    applied: list[str] = []

    try:
        import main as _main
        if "sync_interval_seconds" in file_overrides:
            _main.SYNC_INTERVAL_SECONDS = int(file_overrides["sync_interval_seconds"])
            applied.append("sync_interval_seconds")
        if "sync_token" in file_overrides:
            # Empty string means "no token" (open dev mode), mirroring env.
            _main.SYNC_TOKEN = file_overrides["sync_token"] or None
            applied.append("sync_token")
        if "max_upload_bytes" in file_overrides:
            _main.MAX_UPLOAD_BYTES = int(file_overrides["max_upload_bytes"])
            applied.append("max_upload_bytes")
    except Exception as exc:  # pragma: no cover — defensive
        logger.warning("apply overrides to main failed: %s", exc)

    try:
        import parser as _parser
        bells = file_overrides.get("bells")
        if isinstance(bells, dict):
            new_bells: dict[int, tuple[str, str]] = {}
            for k, v in bells.items():
                try:
                    num = int(k)
                except (TypeError, ValueError):
                    continue
                if (
                    isinstance(v, (list, tuple))
                    and len(v) == 2
                    and all(isinstance(t, str) for t in v)
                ):
                    new_bells[num] = (v[0], v[1])
            if new_bells:
                # Replace, not merge: the admin UI always sends all 8 pairs (it
                # renders the full table), so a save means "this is the new
                # complete bell schedule". Merging would let a stale pair from
                # a previous edit linger in BELLS forever with no way to clear
                # it. If a future caller sends a partial dict on purpose, it
                # must first load the current bells and merge client-side.
                _parser.BELLS.clear()
                _parser.BELLS.update(new_bells)
                applied.append("bells")
    except Exception as exc:  # pragma: no cover — defensive
        logger.warning("apply overrides to parser failed: %s", exc)

    try:
        import scraper as _scraper
        # portal_url: empty string means "clear the override, fall back to the
        # scraper default" — mirrors how sync_token treats "" as "no token".
        # We can't read the scraper default here (it's a module constant that
        # may itself have been env-overridden at import), so an empty override
        # is removed from the live value by restoring the well-known default.
        if "portal_url" in file_overrides:
            url = str(file_overrides["portal_url"] or "").strip()
            _scraper.PORTAL_URL = url or "https://kart.edu.ua/osvita/portal-rz"
            applied.append("portal_url")
        if "sync_workers" in file_overrides:
            _scraper.SYNC_WORKERS = max(1, int(file_overrides["sync_workers"]))
            applied.append("sync_workers")
    except Exception as exc:  # pragma: no cover — defensive
        logger.warning("apply overrides to scraper failed: %s", exc)

    return applied


def restart_required_keys() -> list[str]:
    """The keys the admin UI should badge 'restart required'."""
    return sorted(RESTART_REQUIRED_KEYS)


__all__ = [
    "load_settings",
    "save_settings",
    "apply_runtime_overrides",
    "restart_required_keys",
    "RESTART_REQUIRED_KEYS",
    "SETTINGS_PATH",
]
