"""Integration tests for database.query_lessons teacher/group filtering."""

import pathlib
import tempfile

import database


def _fresh_db(monkeypatch) -> None:
    tmp = pathlib.Path(tempfile.mkdtemp()) / "test.db"
    monkeypatch.setattr(database, "DB_PATH", tmp)
    database.init_db()


def _seed(items: list[dict]) -> None:
    database.replace_source_lessons("http://x", "hash1", items, 0)


def _lesson(teacher: str | None, subject: str, n: int = 1) -> dict:
    return {
        "date": "24.11.2026",
        "group": "101-ЛЛГ-з26",
        "lesson_number": n,
        "time_start": "09:00",
        "time_end": "10:20",
        "subject": subject,
        "room": "2.123",
        "lesson_type": "лк",
        "teacher": teacher,
        "meeting_url": None,
        "meeting_code": None,
        "meeting_password": None,
        "raw": "x",
    }


def test_query_by_teacher_partial_case_insensitive(monkeypatch):
    _fresh_db(monkeypatch)
    _seed([
        _lesson("Бабенко А. О.", "Нарисна геом.", 1),
        _lesson("Близнюк І. П.", "Фізика", 2),
    ])

    res = database.query_lessons(teacher="баб")
    assert len(res) == 1
    assert res[0]["teacher"] == "Бабенко А. О."
    assert res[0]["subject"] == "Нарисна геом."


def test_query_by_teacher_full_name_with_spaces(monkeypatch):
    _fresh_db(monkeypatch)
    _seed([
        _lesson("Бабенко А. О.", "Нарисна геом.", 1),
        _lesson("Близнюк І. П.", "Фізика", 2),
    ])

    res = database.query_lessons(teacher="Близнюк І. П.")
    assert len(res) == 1
    assert res[0]["teacher"] == "Близнюк І. П."


def test_query_by_teacher_no_match(monkeypatch):
    _fresh_db(monkeypatch)
    _seed([_lesson("Бабенко А. О.", "Нарисна геом.", 1)])
    assert database.query_lessons(teacher="Невідомий") == []


def test_query_by_group_returns_all_for_group(monkeypatch):
    _fresh_db(monkeypatch)
    _seed([
        _lesson("Бабенко А. О.", "Нарисна геом.", 1),
        _lesson("Близнюк І. П.", "Фізика", 2),
    ])
    assert len(database.query_lessons(group="101-ЛЛГ-з26")) == 2


def test_query_by_group_and_teacher_combined(monkeypatch):
    _fresh_db(monkeypatch)
    _seed([
        _lesson("Бабенко А. О.", "Нарисна геом.", 1),
        _lesson("Близнюк І. П.", "Фізика", 2),
    ])
    res = database.query_lessons(group="101-ЛЛГ-з26", teacher="баб")
    assert len(res) == 1
    assert res[0]["teacher"] == "Бабенко А. О."


def test_init_db_sets_user_version_to_current(monkeypatch):
    """A fresh DB must end up at the latest migration version so _migrate
    doesn't redo work on every start."""
    _fresh_db(monkeypatch)
    with database.get_connection() as conn:
        version = conn.execute("PRAGMA user_version").fetchone()[0]
    assert version == database.LATEST_SCHEMA_VERSION, (
        f"expected v{database.LATEST_SCHEMA_VERSION} (latest), got {version}"
    )


def test_migrate_adds_columns_to_legacy_db(monkeypatch):
    """A pre-existing DB that predates source_type/source_name (version 0,
    no columns) must be upgraded in place without losing data."""
    tmp = pathlib.Path(tempfile.mkdtemp()) / "legacy.db"
    monkeypatch.setattr(database, "DB_PATH", tmp)
    # Build a legacy DB by hand: tables WITHOUT the new columns, version 0.
    with database.get_connection() as conn:
        conn.executescript(
            """
            CREATE TABLE lessons (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                source_url TEXT NOT NULL,
                date TEXT NOT NULL,
                group_name TEXT NOT NULL,
                lesson_number INTEGER NOT NULL,
                time_start TEXT NOT NULL,
                time_end TEXT NOT NULL,
                subject TEXT NOT NULL,
                room TEXT,
                lesson_type TEXT,
                teacher TEXT,
                meeting_url TEXT,
                meeting_code TEXT,
                meeting_password TEXT,
                raw TEXT NOT NULL
            );
            INSERT INTO lessons (source_url, date, group_name, lesson_number,
                time_start, time_end, subject, raw)
                VALUES ('http://x', '24.11.2026', '101-ЛЛГ-з26', 1,
                '09:00', '10:20', 'Фізика', 'r');
            """
        )
        conn.commit()
    # Now run init_db — _create_schema no-ops on the existing table, _migrate
    # ALTERs the missing columns and bumps user_version.
    database.init_db()
    with database.get_connection() as conn:
        cols = {r["name"] for r in conn.execute("PRAGMA table_info(lessons)")}
        assert "source_type" in cols
        assert "source_name" in cols
        version = conn.execute("PRAGMA user_version").fetchone()[0]
        assert version == database.LATEST_SCHEMA_VERSION
        # The row we inserted before migration must survive.
        row = conn.execute(
            "SELECT subject, source_type FROM lessons WHERE group_name=?",
            ("101-ЛЛГ-з26",),
        ).fetchone()
        assert row["subject"] == "Фізика"
        # The ALTER gave the new column the DEFAULT 'portal'.
        assert row["source_type"] == "portal"


def test_migrate_is_idempotent(monkeypatch):
    """Running init_db twice must not raise and must not change user_version."""
    _fresh_db(monkeypatch)
    database.init_db()  # second call
    database.init_db()  # third call
    with database.get_connection() as conn:
        version = conn.execute("PRAGMA user_version").fetchone()[0]
    assert version == database.LATEST_SCHEMA_VERSION


def test_delete_manual_file_logs_real_lesson_count(monkeypatch):
    """Regression: delete_manual_file used to write conn.total_changes into the
    change_logs removed_count column. total_changes is a *cumulative* counter
    of every row this connection touched (the manual_files delete, the lessons
    delete, and any earlier writes), so the audit number was always wrong. The
    recorded removed_count must equal the number of lesson rows actually
    removed by this delete."""
    _fresh_db(monkeypatch)

    # 5 lessons with distinct signatures so all of them persist (no dedup).
    items = [
        {
            "date": "24.11.2026",
            "group": f"101-ЛЛГ-з{n}6",
            "lesson_number": n + 1,
            "time_start": "09:00",
            "time_end": "10:20",
            "subject": f"Предмет {n}",
            "room": "2.123",
            "lesson_type": "лк",
            "teacher": "Бабенко А. О.",
            "meeting_url": None,
            "meeting_code": None,
            "meeting_password": None,
            "raw": "x",
        }
        for n in range(5)
    ]
    result = database.add_manual_file("test.pdf", "h1", items, 0, "note")
    assert result["lessons"] == 5

    deleted = database.delete_manual_file(result["manual_id"])
    assert deleted is True

    with database.get_connection() as conn:
        rows = conn.execute(
            "SELECT source_url, added_count, removed_count FROM change_logs "
            "ORDER BY id"
        ).fetchall()

    # Two audit entries: the insert (added=5) and the delete (removed=5).
    assert len(rows) == 2
    assert rows[0]["added_count"] == 5
    assert rows[0]["removed_count"] == 0
    assert rows[1]["added_count"] == 0
    # The bug wrote a cumulative counter (>= 2 and unrelated to 5) here.
    assert rows[1]["removed_count"] == 5


def test_delete_manual_file_returns_false_for_missing_id(monkeypatch):
    """Deleting an id that doesn't exist is a no-op: returns False, no audit
    row is written, nothing else changes."""
    _fresh_db(monkeypatch)
    deleted = database.delete_manual_file(999)
    assert deleted is False
    with database.get_connection() as conn:
        n = conn.execute("SELECT COUNT(*) FROM change_logs").fetchone()[0]
    assert n == 0
