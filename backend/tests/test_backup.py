"""Tests for the off-site backup module.

We never touch a real S3 endpoint: the tests stub the boto3 client with an
in-memory fake so the upload/download logic is exercised end-to-end without
network or credentials. A separate test verifies the disabled (no-env) path
is a clean no-op.
"""

import pathlib
import sqlite3
import tempfile

import backup
import database


class _FakeS3Client:
    """In-memory stand-in for boto3.client('s3', ...). Records uploaded
    objects and serves them back via download_file / list_objects_v2 /
    delete_object, mirroring the methods backup.py actually calls."""

    def __init__(self):
        # key -> bytes
        self.store: dict[str, bytes] = {}

    def upload_file(self, local_path: str, bucket: str, key: str):
        self.store[key] = pathlib.Path(local_path).read_bytes()

    def download_file(self, bucket: str, key: str, local_path: str):
        pathlib.Path(local_path).write_bytes(self.store[key])

    def list_objects_v2(self, *, Bucket: str, Prefix: str):
        # Mirror boto3's shape: Contents is a list of {Key, LastModified}.
        # We don't track real timestamps; sort by insertion order is fine
        # because _latest_key and _prune_old both sort by LastModified and
        # fall back to key order, and tests rely only on count, not order.
        import datetime
        contents = []
        for i, key in enumerate(sorted(self.store)):
            contents.append(
                {"Key": key, "LastModified": datetime.datetime(2024, 1, 1, 0, 0, i)}
            )
        return {"Contents": contents}

    def delete_object(self, *, Bucket: str, Key: str):
        self.store.pop(Key, None)


def _enable_backup(monkeypatch):
    """Flip the module-level env-derived flags so is_enabled() is True, and
    replace the lazy _client() with a fake. Returns the fake so the test can
    inspect what landed in the bucket."""
    monkeypatch.setattr(backup, "_S3_BUCKET", "test-bucket")
    monkeypatch.setattr(backup, "_S3_ENDPOINT", "https://s3.example")
    monkeypatch.setattr(backup, "_S3_ACCESS_KEY", "ak")
    monkeypatch.setattr(backup, "_S3_SECRET_KEY", "sk")
    monkeypatch.setattr(backup, "_S3_REGION", "us-east-1")
    fake = _FakeS3Client()
    monkeypatch.setattr(backup, "_client", lambda: fake)
    return fake


def _fresh_db(monkeypatch) -> None:
    tmp = pathlib.Path(tempfile.mkdtemp()) / "test.db"
    monkeypatch.setattr(database, "DB_PATH", tmp)
    database.init_db()


def _seed_one_lesson():
    database.replace_source_lessons(
        "http://x", "h1",
        [
            {
                "date": "24.11.2026",
                "group": "101-ЛЛГ-з26",
                "lesson_number": 1,
                "time_start": "09:00",
                "time_end": "10:20",
                "subject": "Фізика",
                "lesson_type": "лк",
                "teacher": "Бабенко А. О.",
                "raw": "r",
            }
        ],
        0,
    )


def test_backup_disabled_is_noop(monkeypatch):
    """When no bucket is configured, backup_database returns None and never
    touches the filesystem."""
    monkeypatch.delenv("BACKUP_S3_BUCKET", raising=False)
    monkeypatch.setattr(backup, "_S3_BUCKET", "")
    _fresh_db(monkeypatch)
    assert backup.is_enabled() is False
    assert backup.backup_database(reason="sync") is None
    assert backup.restore_if_empty() is False


def test_backup_uploads_snapshot(monkeypatch):
    """A successful backup produces exactly one object in the bucket keyed
    with the reason suffix, and the uploaded bytes are a valid SQLite file
    containing the lesson we seeded."""
    _fresh_db(monkeypatch)
    _seed_one_lesson()
    fake = _enable_backup(monkeypatch)
    key = backup.backup_database(reason="sync")
    assert key is not None
    assert key.endswith("-sync.db")
    assert key in fake.store
    # The uploaded bytes are a valid SQLite DB containing our lesson.
    tmp = pathlib.Path(tempfile.mkstemp(suffix=".db")[1])
    tmp.write_bytes(fake.store[key])
    with sqlite3.connect(str(tmp)) as conn:
        row = conn.execute(
            "SELECT subject FROM lessons WHERE group_name=?", ("101-ЛЛГ-з26",)
        ).fetchone()
    assert row is not None and row[0] == "Фізика"


def test_backup_removes_temporary_snapshot_after_upload_failure(monkeypatch):
    _fresh_db(monkeypatch)
    _seed_one_lesson()
    _enable_backup(monkeypatch)
    created_paths = []
    real_mkstemp = backup.tempfile.mkstemp

    def track_mkstemp(*args, **kwargs):
        descriptor, path = real_mkstemp(*args, **kwargs)
        created_paths.append(pathlib.Path(path))
        return descriptor, path

    class _FailingClient:
        def upload_file(self, *_args):
            raise OSError("upload unavailable")

    monkeypatch.setattr(backup.tempfile, "mkstemp", track_mkstemp)
    monkeypatch.setattr(backup, "_client", lambda: _FailingClient())

    assert backup.backup_database(reason="sync") is None
    assert len(created_paths) == 1
    assert not created_paths[0].exists()


def test_restore_pulls_latest_when_local_empty(monkeypatch):
    """On a fresh container (empty local DB), restore_if_empty downloads the
    newest backup and the lesson it held becomes queryable locally."""
    _fresh_db(monkeypatch)
    _seed_one_lesson()
    _enable_backup(monkeypatch)
    # Produce a backup to restore from.
    backup.backup_database(reason="sync")

    # Simulate a redeploy: wipe the local DB file entirely.
    database.DB_PATH.unlink()
    # init_db recreates an empty file; restore then overwrites it.
    database.init_db()
    assert backup.restore_if_empty() is True

    with database.get_connection() as conn:
        count = conn.execute("SELECT COUNT(*) FROM lessons").fetchone()[0]
    assert count == 1


def test_restore_skips_when_local_has_data(monkeypatch):
    """If the local DB already has rows (graceful restart), restore must be a
    no-op so we don't overwrite newer local data with a stale backup."""
    _fresh_db(monkeypatch)
    _seed_one_lesson()
    fake = _enable_backup(monkeypatch)
    backup.backup_database(reason="sync")
    # Local still has the lesson → restore should refuse and return False.
    assert backup.restore_if_empty() is False
    assert fake.store  # bucket untouched by the restore attempt


def test_restore_rejects_corrupt_snapshot_without_replacing_database(monkeypatch):
    _fresh_db(monkeypatch)
    fake = _enable_backup(monkeypatch)
    fake.store["schedule-backups/corrupt.db"] = b"not a sqlite database"

    assert backup.restore_if_empty() is False
    with database.get_connection() as conn:
        tables = {
            row["name"]
            for row in conn.execute(
                "SELECT name FROM sqlite_master WHERE type = 'table'"
            )
        }
    assert "lessons" in tables
    assert "manual_files" in tables


def test_prune_keeps_only_recent(monkeypatch):
    """With BACKUP_KEEP=2, after a third upload only the two newest remain."""
    _fresh_db(monkeypatch)
    _seed_one_lesson()
    monkeypatch.setattr(backup, "_KEEP", 2)
    fake = _enable_backup(monkeypatch)
    for reason in ("a", "b", "c"):
        backup.backup_database(reason=reason)
    assert len(fake.store) == 2
    # The oldest ("a") should have been pruned.
    remaining = sorted(fake.store)
    assert not any(k.endswith("-a.db") for k in remaining)
