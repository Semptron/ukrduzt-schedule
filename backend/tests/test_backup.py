"""Tests for backup_db.py and restore_db.py."""

from __future__ import annotations

import datetime
import gzip
import importlib.util
import sqlite3
import sys
from pathlib import Path

import pytest

_TESTS_DIR = Path(__file__).resolve().parent
_BACKEND_DIR = _TESTS_DIR.parent
_REPO_ROOT = _BACKEND_DIR.parent


def _resolve_script_path(rel_path: str) -> Path:
    for base in (_BACKEND_DIR, _REPO_ROOT):
        candidate = base / rel_path
        if candidate.is_file():
            return candidate
    pytest.skip(f"Optional script not present in repository: {rel_path}")


def _load_module(name: str, rel_path: str):
    path = _resolve_script_path(rel_path)
    spec = importlib.util.spec_from_file_location(name, path)
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


backup_mod = _load_module("backup_db", "scripts/backup_db.py")
restore_mod = _load_module("restore_db", "scripts/restore_db.py")


class _FakeS3Client:
    """In-memory fake of a boto3 S3 client sufficient for backup & restore."""

    def __init__(self, fail_put: bool = False):
        self.fail_put = fail_put
        self.store: dict[str, bytes] = {}
        self.buckets_created: list[str] = []

    def head_bucket(self, Bucket: str):
        if Bucket not in self.buckets_created:
            raise RuntimeError("NoSuchBucket")

    def create_bucket(self, **kwargs):
        self.buckets_created.append(kwargs["Bucket"])

    def put_object(self, *, Bucket: str, Key: str, Body: bytes, **kwargs):
        if self.fail_put:
            raise RuntimeError("Simulated S3 upload failure")
        self.store[Key] = bytes(Body)

    def list_objects_v2(self, *, Bucket: str, Prefix: str):
        base = datetime.datetime(2024, 1, 1, 0, 0, 0)
        contents = [
            {
                "Key": key,
                "LastModified": base + datetime.timedelta(seconds=i),
            }
            for i, key in enumerate(sorted(self.store))
            if key.startswith(Prefix)
        ]
        return {"Contents": contents}

    def get_object(self, *, Bucket: str, Key: str):
        if Key not in self.store:
            raise KeyError(Key)

        class _Body:
            def __init__(self, data: bytes):
                self._data = data

            def read(self) -> bytes:
                return self._data

        return {"Body": _Body(self.store[Key])}


def _make_sample_db(db_path: Path, rows: list[tuple[str, str]]) -> None:
    db_path.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(db_path)
    conn.execute("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT, date TEXT)")
    conn.executemany("INSERT INTO items (name, date) VALUES (?, ?)", rows)
    conn.commit()
    conn.close()


def _count_rows(db_path: Path) -> int:
    conn = sqlite3.connect(db_path)
    try:
        return conn.execute("SELECT COUNT(*) FROM items").fetchone()[0]
    finally:
        conn.close()


def test_backup_creates_valid_gzip_and_uploads(tmp_path: Path, monkeypatch):
    db_path = tmp_path / "schedule.db"
    _make_sample_db(db_path, [("Math", "01.12.2026"), ("Physics", "02.12.2026")])

    fake_s3 = _FakeS3Client()
    monkeypatch.setattr(backup_mod, "_make_s3_client", lambda: fake_s3)

    key = backup_mod.run_backup(db_path=db_path, bucket="test-bucket", prefix="backups")
    assert key.startswith("backups/schedule_")
    assert key.endswith(".db.gz")
    assert key in fake_s3.store

    raw_gz = fake_s3.store[key]
    decompressed = gzip.decompress(raw_gz)
    assert decompressed[:15] == b"SQLite format 3"

    restored_check = tmp_path / "check.db"
    restored_check.write_bytes(decompressed)
    assert _count_rows(restored_check) == 2


def test_backup_raises_on_missing_db(tmp_path: Path, monkeypatch):
    missing = tmp_path / "does_not_exist.db"
    fake_s3 = _FakeS3Client()
    monkeypatch.setattr(backup_mod, "_make_s3_client", lambda: fake_s3)

    with pytest.raises(FileNotFoundError):
        backup_mod.run_backup(db_path=missing, bucket="test-bucket")


def test_backup_propagates_upload_error(tmp_path: Path, monkeypatch):
    db_path = tmp_path / "schedule.db"
    _make_sample_db(db_path, [("Math", "01.12.2026")])

    fake_s3 = _FakeS3Client(fail_put=True)
    monkeypatch.setattr(backup_mod, "_make_s3_client", lambda: fake_s3)

    with pytest.raises(RuntimeError, match="Simulated S3 upload failure"):
        backup_mod.run_backup(db_path=db_path, bucket="test-bucket")


def test_restore_recovers_db_when_missing(tmp_path: Path, monkeypatch):
    src_db = tmp_path / "src.db"
    _make_sample_db(src_db, [("History", "03.12.2026"), ("CS", "04.12.2026")])

    fake_s3 = _FakeS3Client()
    monkeypatch.setattr(backup_mod, "_make_s3_client", lambda: fake_s3)
    monkeypatch.setattr(restore_mod, "_make_s3_client", lambda: fake_s3)

    backup_mod.run_backup(db_path=src_db, bucket="test-bucket", prefix="backups")

    target_db = tmp_path / "restored" / "schedule.db"
    assert not target_db.exists()

    restored_key = restore_mod.restore_latest(
        db_path=target_db, bucket="test-bucket", prefix="backups"
    )
    assert restored_key is not None
    assert target_db.exists()
    assert _count_rows(target_db) == 2


def test_restore_skips_when_db_already_has_data(tmp_path: Path, monkeypatch):
    src_db = tmp_path / "src.db"
    _make_sample_db(src_db, [("Old", "01.01.2025")])

    fake_s3 = _FakeS3Client()
    monkeypatch.setattr(backup_mod, "_make_s3_client", lambda: fake_s3)
    monkeypatch.setattr(restore_mod, "_make_s3_client", lambda: fake_s3)

    backup_mod.run_backup(db_path=src_db, bucket="test-bucket", prefix="backups")

    existing_db = tmp_path / "existing.db"
    _make_sample_db(existing_db, [("Current1", "05.12.2026"), ("Current2", "06.12.2026")])

    res = restore_mod.restore_latest(
        db_path=existing_db, bucket="test-bucket", prefix="backups", force=False
    )
    assert res is None
    assert _count_rows(existing_db) == 2

    res_force = restore_mod.restore_latest(
        db_path=existing_db, bucket="test-bucket", prefix="backups", force=True
    )
    assert res_force is not None
    assert _count_rows(existing_db) == 1
