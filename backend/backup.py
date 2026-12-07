"""Off-site SQLite backup / restore, so an ephemeral Render disk (every
redeploy wipes the local filesystem) doesn't lose the curator's manual
uploads (Розділ 2).

Design
- A backup is a byte-copy of the live SQLite file produced by the standard
  ``Connection.backup()`` API (online, safe while the app is writing), then
  uploaded to an S3-compatible bucket. Restore is the inverse: download the
  newest key, overwrite the local DB, then run init_db() so any pending
  migrations apply on top.
- Storage is configured purely via env vars. When the bucket is not
  configured (no endpoint/keys), every operation is a logged no-op — local
  dev and the test suite keep working without credentials.
- Retention: keep the last ``BACKUP_KEEP`` objects (default 14). Older keys
  are deleted after each successful upload so the bucket doesn't grow
  forever on a free tier.
- boto3 is imported lazily so the module can be imported in environments
  without it (tests stub the storage backend via env to skip network).

Trigger points (called from main.py):
  - lifespan startup: restore_if_empty() — pull the latest backup so a new
    container starts with the data the previous deployment had.
  - scraper.py after replace_source_lessons: backup_database("sync") — every
    successful portal re-sync produces a fresh snapshot.
  - main.py after add_manual_file: backup_database("manual") — a curator's
    upload is the most precious write; back it up immediately.
"""

from __future__ import annotations

import logging
import os
import shutil
import sqlite3
import tempfile
from contextlib import closing
from datetime import datetime, timezone
from pathlib import Path

import database

logger = logging.getLogger("ukrduzt-backup")

# Bucket config. All optional: if BACKUP_S3_BUCKET is unset, the module is
# a no-op (used in tests and local dev).
_S3_ENDPOINT = os.environ.get("BACKUP_S3_ENDPOINT", "").strip()
_S3_BUCKET = os.environ.get("BACKUP_S3_BUCKET", "").strip()
_S3_ACCESS_KEY = os.environ.get("BACKUP_S3_ACCESS_KEY", "").strip()
_S3_SECRET_KEY = os.environ.get("BACKUP_S3_SECRET_KEY", "").strip()
_S3_REGION = os.environ.get("BACKUP_S3_REGION", "").strip()
_KEEP = int(os.environ.get("BACKUP_KEEP", "14") or "14")

_PREFIX = "schedule-backups/"


def is_enabled() -> bool:
    """True when an S3-compatible bucket is configured. Tests use this to
    decide whether to assert on a backup, and main.py uses it to log whether
    restore ran."""
    return bool(_S3_BUCKET)


def _client():
    """Lazily build the boto3 client. Imported here so the module loads even
    when boto3 isn't installed (the no-op path never reaches this)."""
    import boto3  # lazy import — keeps tests/CI from needing boto3
    from botocore.client import Config as BotoConfig

    return boto3.client(
        "s3",
        endpoint_url=_S3_ENDPOINT or None,
        aws_access_key_id=_S3_ACCESS_KEY or None,
        aws_secret_access_key=_S3_SECRET_KEY or None,
        region_name=_S3_REGION or None,
        config=BotoConfig(
            # R2 / MinIO don't speak all AWS regions; force path-style so the
            # bucket name isn't interpreted as a virtual host.
            s3={"addressing_style": "path"},
        ),
    )


def _new_temp_db_path() -> Path:
    """Create a temporary database path without leaking mkstemp's descriptor."""
    descriptor, path = tempfile.mkstemp(suffix=".db")
    os.close(descriptor)
    return Path(path)


def _snapshot_local_db() -> Path:
    """Produce a consistent byte-copy of the live DB at DB_PATH using the
    online backup API. Returns the temp file path; caller deletes it."""
    src = database.DB_PATH
    tmp = _new_temp_db_path()
    try:
        # If the DB does not exist yet, create an empty SQLite file. The next
        # sync will produce a real snapshot.
        if not src.exists():
            with closing(sqlite3.connect(str(tmp))):
                pass
            return tmp
        with closing(sqlite3.connect(str(src))) as src_conn:
            with closing(sqlite3.connect(str(tmp))) as dst_conn:
                src_conn.backup(dst_conn)
        return tmp
    except Exception:
        tmp.unlink(missing_ok=True)
        raise


def _validate_snapshot(path: Path) -> None:
    """Reject corrupt or incomplete backups before replacing the live DB."""
    with closing(sqlite3.connect(str(path))) as conn:
        integrity = conn.execute("PRAGMA integrity_check").fetchone()
        tables = {
            row[0]
            for row in conn.execute(
                "SELECT name FROM sqlite_master WHERE type = 'table'"
            )
        }
    if integrity is None or integrity[0] != "ok":
        raise sqlite3.DatabaseError("Backup integrity check failed")
    if not {"lessons", "manual_files"}.issubset(tables):
        raise sqlite3.DatabaseError("Backup is missing required schedule tables")


def backup_database(reason: str = "sync") -> str | None:
    """Upload a snapshot of the live DB to the configured bucket.

    Returns the uploaded object key on success, None when backup is disabled
    or the upload failed (the caller proceeds — backup failure must never
    block a sync, otherwise we'd lose the data we're trying to protect).
    """
    if not is_enabled():
        return None
    tmp: Path | None = None
    try:
        tmp = _snapshot_local_db()
        ts = datetime.now(tz=timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        key = f"{_PREFIX}{ts}-{reason}.db"
        client = _client()
        client.upload_file(str(tmp), _S3_BUCKET, key)
        logger.info("Backup uploaded: s3://%s/%s", _S3_BUCKET, key)
        _prune_old(client)
        return key
    except Exception as exc:  # broad — never break the sync path
        logger.warning("Backup failed (continuing): %s", exc)
        return None
    finally:
        if tmp is not None:
            try:
                tmp.unlink(missing_ok=True)
            except OSError as exc:
                logger.warning("Temporary backup cleanup failed: %s", exc)


def _prune_old(client) -> None:
    """Keep only the newest _KEEP objects under _PREFIX; delete the rest."""
    try:
        resp = client.list_objects_v2(Bucket=_S3_BUCKET, Prefix=_PREFIX)
        contents = resp.get("Contents", []) or []
        if len(contents) <= _KEEP:
            return
        # Sort oldest first; delete everything beyond the newest _KEEP.
        contents.sort(key=lambda o: o.get("LastModified", ""))
        for obj in contents[: len(contents) - _KEEP]:
            client.delete_object(Bucket=_S3_BUCKET, Key=obj["Key"])
    except Exception as exc:  # broad — retention is best-effort
        logger.warning("Backup prune failed: %s", exc)


def _latest_key(client) -> str | None:
    """Return the newest object key under _PREFIX, or None if the bucket is
    empty."""
    resp = client.list_objects_v2(Bucket=_S3_BUCKET, Prefix=_PREFIX)
    contents = resp.get("Contents", []) or []
    if not contents:
        return None
    contents.sort(key=lambda o: o.get("LastModified", ""))
    return contents[-1]["Key"]


def restore_if_empty() -> bool:
    """On startup, if the local DB has no lessons, pull the latest backup and
    restore it in place, then re-run init_db() so migrations apply.

    Returns True when a restore actually happened, False when disabled, the
    bucket was empty, or the local DB already had data (the common case
    after a graceful restart). Never raises: a restore failure leaves the
    app with an empty DB that the next sync will repopulate.
    """
    if not is_enabled():
        return False
    tmp: Path | None = None
    try:
        # Only restore when the local DB is empty of lessons. After a
        # graceful restart the file is intact and we'd just waste bandwidth.
        with database.get_connection() as conn:
            count = conn.execute("SELECT COUNT(*) FROM lessons").fetchone()[0]
        if count > 0:
            return False

        client = _client()
        key = _latest_key(client)
        if key is None:
            logger.info("Backup bucket empty; starting fresh")
            return False
        tmp = _new_temp_db_path()
        client.download_file(_S3_BUCKET, key, str(tmp))
        _validate_snapshot(tmp)
        target = database.DB_PATH
        target.parent.mkdir(parents=True, exist_ok=True)
        # Replace the local file. WAL sidecars (if any) are stale after the
        # swap, so remove them.
        shutil.move(str(tmp), str(target))
        for sidecar in ("-wal", "-shm"):
            p = Path(str(target) + sidecar)
            p.unlink(missing_ok=True)
        logger.info("Restored DB from s3://%s/%s", _S3_BUCKET, key)
        # Apply any pending migrations on top of the restored schema.
        database.init_db()
        return True
    except Exception as exc:  # broad — startup must not crash on backup
        logger.warning("Restore failed (starting with empty DB): %s", exc)
        return False
    finally:
        if tmp is not None:
            try:
                tmp.unlink(missing_ok=True)
            except OSError as exc:
                logger.warning("Temporary restore cleanup failed: %s", exc)
