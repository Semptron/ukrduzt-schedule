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


# ---------------------------------------------------------------------------
# DB path resolver — recovers from a typo'd seed filename (hedule.db etc.)
# ---------------------------------------------------------------------------
# Regression: uploading the seed DB via the GitHub web UI mangled "schedule.db"
# to "hedule.db" (lost the "sc" prefix). The container then shipped a dead seed
# while init_db silently created a fresh empty schedule.db, leaving the schedule
# empty until a sync finished. The resolver scans data/ for a real seeded DB.

import sqlite3 as _sqlite3


def _make_seeded_db(path: pathlib.Path, lessons: int = 5) -> None:
    """Create a real schedule-shaped SQLite DB with `lessons` rows."""
    conn = _sqlite3.connect(str(path))
    conn.execute(
        "CREATE TABLE lessons (id INTEGER PRIMARY KEY, group_name TEXT)"
    )
    conn.executemany(
        "INSERT INTO lessons (group_name) VALUES (?)",
        [("101-ЛЛГ-з26",)] * lessons,
    )
    conn.commit()
    conn.close()


def _make_empty_db(path: pathlib.Path) -> None:
    """A SQLite DB with no lessons table (a scratch / fresh-init file)."""
    conn = _sqlite3.connect(str(path))
    conn.execute("CREATE TABLE scratch (id INTEGER)")
    conn.commit()
    conn.close()


def _resolve_in(tmp_dir: pathlib.Path) -> pathlib.Path:
    """Point database.DB_DIR at tmp_dir and re-resolve. Returns chosen path."""
    monkey_db_dir = tmp_dir
    # _resolve_db_path reads the module-level DB_DIR; patch it then re-run.
    orig_dir = database.DB_DIR
    database.DB_DIR = monkey_db_dir
    try:
        return database._resolve_db_path()
    finally:
        database.DB_DIR = orig_dir


def test_resolver_prefers_canonical_when_present_and_seeded(tmp_path):
    """schedule.db with real data wins over a hedule.db neighbour."""
    (tmp_path).mkdir(exist_ok=True)
    _make_seeded_db(tmp_path / "schedule.db", lessons=10)
    _make_seeded_db(tmp_path / "hedule.db", lessons=5)
    assert _resolve_in(tmp_path).name == "schedule.db"


def test_resolver_adopts_hedule_db_when_canonical_missing(tmp_path):
    """The historical 'hedule.db' typo is adopted when schedule.db is absent."""
    _make_seeded_db(tmp_path / "hedule.db", lessons=2707)
    chosen = _resolve_in(tmp_path)
    assert chosen.name == "hedule.db"


def test_resolver_adopts_hedule_when_canonical_empty(tmp_path):
    """An empty canonical (init_db just made it) must NOT shadow a real seed.

    This is the Render scenario: container starts, init_db creates an empty
    schedule.db, but hedule.db ships with 2707 lessons next to it. The resolver
    must pick the seeded one or the schedule looks empty until sync finishes.
    """
    _make_empty_db(tmp_path / "schedule.db")  # fresh, no lessons table
    _make_seeded_db(tmp_path / "hedule.db", lessons=2707)
    chosen = _resolve_in(tmp_path)
    assert chosen.name == "hedule.db"


def test_resolver_ignores_non_sqlite_files(tmp_path):
    """A random binary file renamed to .db is never adopted."""
    (tmp_path / "junk.db").write_bytes(b"\x00" * 100)
    _make_seeded_db(tmp_path / "hedule.db", lessons=3)
    assert _resolve_in(tmp_path).name == "hedule.db"


def test_resolver_ignores_scratch_db_with_no_lessons(tmp_path):
    """A scratch.db (SQLite but no lessons table) can't hijack the schedule."""
    _make_empty_db(tmp_path / "scratch.db")
    # No seeded candidate, no name-matched file → fall back to canonical.
    chosen = _resolve_in(tmp_path)
    assert chosen.name == "schedule.db"


def test_resolver_falls_back_to_canonical_when_no_data_dir(tmp_path):
    """No data/ at all → canonical path (init_db will mkdir + create)."""
    empty = tmp_path / "elsewhere"
    empty.mkdir()
    # Point DB_DIR at a dir with no .db files.
    chosen = database._resolve_db_path.__wrapped__ if hasattr(
        database._resolve_db_path, "__wrapped__") else None
    # Direct call with patched DB_DIR.
    orig = database.DB_DIR
    database.DB_DIR = empty
    try:
        result = database._resolve_db_path()
    finally:
        database.DB_DIR = orig
    assert result.name == "schedule.db"


def test_resolver_env_override_wins(tmp_path, monkeypatch):
    """UKRDUTZ_DB_PATH env var is the ops escape hatch — always wins."""
    _make_seeded_db(tmp_path / "hedule.db", lessons=99)
    monkeypatch.setenv("UKRDUTZ_DB_PATH", str(tmp_path / "custom.db"))
    orig = database.DB_DIR
    database.DB_DIR = tmp_path
    try:
        assert database._resolve_db_path() == tmp_path / "custom.db"
    finally:
        database.DB_DIR = orig
        monkeypatch.delenv("UKRDUTZ_DB_PATH", raising=False)


def test_db_has_lessons_detects_seed(tmp_path):
    """_db_has_lessons is the seed detector: True for real data, False otherwise."""
    seeded = tmp_path / "seeded.db"
    _make_seeded_db(seeded, lessons=1)
    empty = tmp_path / "empty.db"
    _make_empty_db(empty)
    assert database._db_has_lessons(seeded) is True
    assert database._db_has_lessons(empty) is False
    assert database._db_has_lessons(tmp_path / "nonexistent.db") is False


def test_apply_resolved_db_path_pins_module_global(tmp_path, monkeypatch):
    """_apply_resolved_db_path updates the module-level DB_PATH."""
    _make_seeded_db(tmp_path / "hedule.db", lessons=5)
    monkeypatch.setattr(database, "DB_DIR", tmp_path)
    # _apply_resolved_db_path writes the module global DB_PATH; patch it under
    # monkeypatch too so the change is auto-reverted after the test and doesn't
    # leak into test_main (which would then init_db against a partial-schema
    # scratch DB and fail with "no such column: date").
    monkeypatch.setattr(database, "DB_PATH", database.DB_PATH)
    database._apply_resolved_db_path()
    assert database.DB_PATH.name == "hedule.db"
