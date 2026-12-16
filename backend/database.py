import os
import sqlite3
from pathlib import Path
from parser import normalize_teacher_name
from quality import is_valid_group, is_valid_teacher, sanitize_lesson

# Preferred DB filename. The web-upload path on GitHub (and a careless `mv`)
# has been seen to mangle this to "hedule.db" (losing the "sc" prefix) or
# "chedule.db" — the container then ships a dead seed file while init_db()
# silently creates a fresh empty one. _resolve_db_path() below recovers from
# that by scanning data/ for a plausible SQLite DB if the preferred name is
# absent, so a typo'd upload self-heals instead of leaving the schedule empty.
DB_FILENAME = "schedule.db"
DB_DIR = Path("data")
DB_PATH = DB_DIR / DB_FILENAME


def _resolve_db_path() -> Path:
    """Return the DB path to use, recovering from a typo'd seed filename.

    Order of preference:
    1. ``UKRDUTZ_DB_PATH`` env override (escape hatch for ops).
    2. ``data/schedule.db`` (the canonical name) — used if it exists AND has a
       ``lessons`` table with rows. An empty canonical (e.g. init_db just
       created it fresh on a container that also ships a typo'd full seed like
       ``hedule.db``) is NOT trusted on its own — see step 4.
    3. The largest ``*.db`` file in ``data/`` whose header is ``SQLite format 3``
       AND which has a non-empty ``lessons`` table — this catches the historical
       ``hedule.db`` mangling. Largest wins because the seed (2707 lessons,
       ~1.6 MB) must beat an empty ~45 KB scratch DB. If two candidates are
       near-equal, the one matching ``schedule``/``hedule``/``chedule`` in name
       wins as a tiebreaker.
    4. If no seeded candidate is found, fall back to the canonical path (which
       init_db will then create/fill via sync) — so a clean install behaves
       unchanged. A *present but empty* canonical also falls through to here so
       the sync loop can populate it rather than silently adopting a scratch DB.
    """
    env = os.environ.get("UKRDUTZ_DB_PATH")
    if env:
        return Path(env)

    if not DB_DIR.is_dir():
        return DB_DIR / DB_FILENAME  # init_db() will mkdir + create it

    candidates = []
    for p in DB_DIR.glob("*.db"):
        try:
            size = p.stat().st_size
        except OSError:
            continue
        # Verify it's actually SQLite (magic: "SQLite format 3\0"). A truncated
        # upload or a stray file must not be adopted as the schedule DB.
        try:
            with open(p, "rb") as fh:
                magic = fh.read(16)
        except OSError:
            continue
        if magic != b"SQLite format 3\x00":
            continue
        # A real schedule seed has a non-empty lessons table. An empty file
        # (fresh init_db, WAL scratch, partial upload) is NOT a valid seed —
        # don't let it shadow a real one. We probe defensively (any error →
        # treat as non-seed) so a corrupt DB never crashes the resolver.
        seeded = _db_has_lessons(p)
        name_hint = 1 if any(t in p.name.lower()
                             for t in ("schedule", "hedule", "chedule")) else 0
        candidates.append((seeded, name_hint, size, p))

    if not candidates:
        return DB_DIR / DB_FILENAME  # nothing real to adopt; init_db creates fresh

    # Prefer a SEEDED candidate (real schedule data). Only if none is seeded do
    # we consider non-seeded files — and even then only a name-matched one, so a
    # stray scratch.db can't hijack the schedule. If nothing qualifies, fall
    # back to the canonical path so init_db + sync populate it cleanly.
    seeded = [c for c in candidates if c[0]]
    if seeded:
        # Sort seeded by name-hint then size desc: the real seed (~1.6 MB,
        # 2707 lessons) outranks a smaller seeded file; name match breaks ties.
        seeded.sort(key=lambda c: (c[1], c[2]), reverse=True)
        return seeded[0][3]

    # No seeded file. Prefer a name-matched non-seeded one (e.g. an empty
    # schedule.db that init_db will fill) over a scratch.db we've never seen.
    name_matched = [c for c in candidates if c[1]]
    if name_matched:
        name_matched.sort(key=lambda c: c[2], reverse=True)
        return name_matched[0][3]

    return DB_DIR / DB_FILENAME  # nothing plausible; let init_db create canonical


def _db_has_lessons(path: Path) -> bool:
    """True if ``path`` is a SQLite DB with a ``lessons`` table holding ≥1 row.

    Used by _resolve_db_path to tell a real seed from an empty scratch file.
    Any error (corrupt DB, locked, missing table) → False, never raises.
    """
    try:
        conn = sqlite3.connect(str(path), timeout=2.0)
        try:
            row = conn.execute(
                "SELECT count(*) FROM sqlite_master "
                "WHERE type='table' AND name='lessons'"
            ).fetchone()
            if not row or row[0] == 0:
                return False
            return conn.execute("SELECT count(*) FROM lessons").fetchone()[0] > 0
        finally:
            conn.close()
    except sqlite3.Error:
        return False


def _apply_resolved_db_path() -> None:
    """Resolve once at import time and pin DB_PATH to the result.

    Module-level (not per-call) because changing DB_PATH mid-run would split
    writes across two files. Tests monkeypatch DB_PATH directly and call this
    to re-resolve against their tmp layout.
    """
    global DB_PATH
    DB_PATH = _resolve_db_path()


# Pin DB_PATH to whatever _resolve_db_path finds (canonical, env override, or
# a typo'd-but-real seed like hedule.db). Runs at import; re-runnable by tests.
_apply_resolved_db_path()

# The latest schema version after all migrations in _migrate() have run.
# Bump this when adding a new `if version < N` block to _migrate(). Tests
# assert init_db() lands here so a forgotten bump is caught.
LATEST_SCHEMA_VERSION = 3

# Source-type constants. A lesson row carries one of these so query_lessons
# can prefer a manually-uploaded curator's file over the portal for the same
# (date, group, lesson_number) — the use case is "the site has one schedule
# but the curator sent a different one".
SOURCE_PORTAL = "portal"
SOURCE_MANUAL = "manual"

_UA_ALPHABET = "абвгґдеєжзиіїйклмнопрстуфхцчшщьюя"
_UA_ORDER = {ch: idx for idx, ch in enumerate(_UA_ALPHABET)}


def get_connection() -> sqlite3.Connection:
    DB_PATH.parent.mkdir(parents=True, exist_ok=True)
    conn = sqlite3.connect(DB_PATH, timeout=30.0)
    conn.row_factory = sqlite3.Row
    conn.execute("PRAGMA journal_mode=WAL;")
    conn.execute("PRAGMA synchronous=NORMAL;")
    conn.execute("PRAGMA busy_timeout=30000;")
    return conn


def _normalize_search_key(value: str | None) -> str:
    if not value:
        return ""
    return " ".join(value.lower().split()).replace(" ", "")


def _normalize_date_str(value: str | None) -> str | None:
    if not value:
        return None
    parts = value.strip().split(".")
    if len(parts) != 3:
        return value.strip()
    try:
        day, month, year = int(parts[0]), int(parts[1]), int(parts[2])
        return f"{day:02d}.{month:02d}.{year:04d}"
    except ValueError:
        return value.strip()


def _date_sort_key(date_str: str | None) -> tuple[int, int, int, str]:
    if not date_str:
        return (9999, 12, 31, "")
    parts = date_str.strip().split(".")
    if len(parts) == 3:
        try:
            day, month, year = int(parts[0]), int(parts[1]), int(parts[2])
            return (year, month, day, date_str)
        except ValueError:
            pass
    return (9999, 12, 31, date_str)


def _ua_sort_key(text: str) -> tuple:
    return tuple((_UA_ORDER.get(ch, 100 + ord(ch)), ch) for ch in text.lower())


def _create_schema(conn: sqlite3.Connection) -> None:
    """Create all tables and indexes if they don't yet exist.

    Idempotent: every statement uses IF NOT EXISTS, so this is safe to run on
    a fresh DB (creates everything) and on an existing one (no-op for the
    tables that are already there). It is the "version 0 → 1" baseline; any
    further schema evolution happens via _migrate(), one step per version.
    """
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS synced_files (
            url TEXT PRIMARY KEY,
            sha256 TEXT NOT NULL,
            updated_at TEXT DEFAULT CURRENT_TIMESTAMP
        )
        """
    )
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS lessons (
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
            raw TEXT NOT NULL,
            -- 'portal' (scraped) or 'manual' (uploaded by a curator).
            -- Manual overrides portal for the same (date, group, pair).
            source_type TEXT NOT NULL DEFAULT 'portal',
            -- Human-readable name of the source file, shown in the UI.
            source_name TEXT
        )
        """
    )
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS change_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            source_url TEXT NOT NULL,
            added_count INTEGER NOT NULL,
            removed_count INTEGER NOT NULL,
            warnings_count INTEGER NOT NULL,
            created_at TEXT DEFAULT CURRENT_TIMESTAMP
        )
        """
    )
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS manual_files (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            original_name TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            lesson_count INTEGER NOT NULL DEFAULT 0,
            warnings_count INTEGER NOT NULL DEFAULT 0,
            uploaded_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
            note TEXT
        )
        """
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_lessons_group_date ON lessons(group_name, date)"
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_lessons_teacher ON lessons(teacher)"
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_lessons_teacher_date ON lessons(teacher, date)"
    )

    # --- usage analytics -------------------------------------------------
    # Raw per-request log of schedule lookups. One row per /api/v1/schedule,
    # /api/v1/widget/{group}, /api/v1/schedule.ics hit. Rolled up nightly into
    # daily_group_stats so the raw table stays bounded (the nightly job prunes
    # rows older than 30 days; daily_group_stats keeps the long-term history).
    #
    # device_id is a UUID v4 the Flutter app generates once and stores in
    # SharedPreferences — the ONLY reliable way to count students behind NAT /
    # CGNAT (a dorm's 200 phones share one public IP). When no X-Device-Id
    # header is present we fall back to a sha256 of (User-Agent + IP) so legacy
    # clients still contribute, but that fallback over-merges dorm traffic, so
    # it's labelled "approx" in the UI.
    # ip_hash is sha256(ip + per-deploy salt) — never the raw IP. Used only for
    # coarse geo / abuse signal, not for student counting.
    # group_name is NULL for non-group-scoped hits (e.g. /api/v1/stats).
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS api_usage (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            ts TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
            device_id TEXT NOT NULL,
            ip_hash TEXT,
            endpoint TEXT NOT NULL,
            group_name TEXT,
            status INTEGER NOT NULL DEFAULT 200
        )
        """
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_api_usage_ts ON api_usage(ts)"
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_api_usage_device ON api_usage(device_id, ts)"
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_api_usage_group ON api_usage(group_name, ts)"
    )
    # Pre-aggregated daily rollup, one row per (date, group, endpoint-kind).
    # unique_devices = COUNT(DISTINCT device_id) for that day/group. Built by
    # the nightly rollup job; the admin "Студенти" tab reads this, not the raw
    # log, so a 12-month history costs a few KB instead of MB.
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS daily_group_stats (
            date TEXT NOT NULL,
            group_name TEXT NOT NULL,
            unique_devices INTEGER NOT NULL DEFAULT 0,
            total_requests INTEGER NOT NULL DEFAULT 0,
            app_requests INTEGER NOT NULL DEFAULT 0,
            widget_requests INTEGER NOT NULL DEFAULT 0,
            ical_requests INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (date, group_name)
        )
        """
    )


def _column_exists(conn: sqlite3.Connection, table: str, column: str) -> bool:
    """SQLite has no IF NOT EXISTS on ALTER TABLE ADD COLUMN; introspect."""
    return column in {
        row["name"] for row in conn.execute(f"PRAGMA table_info({table})").fetchall()
    }


def _migrate(conn: sqlite3.Connection) -> None:
    """Run forward-only schema migrations, tracked by PRAGMA user_version.

    Each ``if version < N`` block brings the DB from N-1 to N. The blocks are
    idempotent within their step (they check for the column/index before
    adding) so a partially-applied migration on a crashed process completes
    cleanly on the next start. New schema changes append a new block here;
    never edit an existing one.

    Version history:
      1 — baseline schema (all CREATE TABLE IF NOT EXISTS, handled by
          _create_schema before _migrate runs).
      2 — add source_type / source_name to lessons (the columns ship in the
          baseline CREATE TABLE for new DBs, but pre-existing DBs created
          before these columns existed need ALTER TABLE), plus the
          idx_lessons_source_type index that depends on source_type.
    """
    version = conn.execute("PRAGMA user_version").fetchone()[0]

    if version < 1:
        conn.execute("PRAGMA user_version = 1")
        version = 1

    if version < 2:
        if not _column_exists(conn, "lessons", "source_type"):
            conn.execute(
                "ALTER TABLE lessons ADD COLUMN source_type "
                "TEXT NOT NULL DEFAULT 'portal'"
            )
        if not _column_exists(conn, "lessons", "source_name"):
            conn.execute(
                "ALTER TABLE lessons ADD COLUMN source_name TEXT"
            )
        # The index depends on source_type, so it lives here (after the
        # ALTER) rather than in _create_schema, which runs on legacy DBs
        # that don't yet have the column.
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_lessons_source_type "
            "ON lessons(source_type)"
        )
        conn.execute("PRAGMA user_version = 2")
        version = 2

    if version < 3:
        # Usage analytics: raw per-request log + nightly daily rollup. The
        # CREATE TABLE IF NOT EXISTS in _create_schema handles fresh DBs; this
        # block brings legacy (pre-analytics) DBs up to the same schema. See
        # _create_schema for the column rationale (device_id vs ip_hash).
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS api_usage (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                ts TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
                device_id TEXT NOT NULL,
                ip_hash TEXT,
                endpoint TEXT NOT NULL,
                group_name TEXT,
                status INTEGER NOT NULL DEFAULT 200
            )
            """
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_api_usage_ts ON api_usage(ts)"
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_api_usage_device "
            "ON api_usage(device_id, ts)"
        )
        conn.execute(
            "CREATE INDEX IF NOT EXISTS idx_api_usage_group "
            "ON api_usage(group_name, ts)"
        )
        conn.execute(
            """
            CREATE TABLE IF NOT EXISTS daily_group_stats (
                date TEXT NOT NULL,
                group_name TEXT NOT NULL,
                unique_devices INTEGER NOT NULL DEFAULT 0,
                total_requests INTEGER NOT NULL DEFAULT 0,
                app_requests INTEGER NOT NULL DEFAULT 0,
                widget_requests INTEGER NOT NULL DEFAULT 0,
                ical_requests INTEGER NOT NULL DEFAULT 0,
                PRIMARY KEY (date, group_name)
            )
            """
        )
        conn.execute("PRAGMA user_version = 3")
        version = 3


def init_db() -> None:
    with get_connection() as conn:
        _create_schema(conn)
        _migrate(conn)
        conn.commit()

def get_file_hash(url: str) -> str | None:
    with get_connection() as conn:
        row = conn.execute(
            "SELECT sha256 FROM synced_files WHERE url = ?", (url,)
        ).fetchone()
        return row["sha256"] if row else None


def _lesson_signature(row: dict | sqlite3.Row) -> tuple:
    return (
        row["date"],
        row["group"] if isinstance(row, dict) else row["group_name"],
        row["lesson_number"],
        row["subject"],
        row["lesson_type"],
        row["teacher"],
    )


def replace_source_lessons(
    source_url: str,
    file_hash: str,
    items: list[dict],
    warnings_count: int = 0,
    *,
    source_type: str = SOURCE_PORTAL,
    source_name: str | None = None,
) -> dict:
    with get_connection() as conn:
        old_rows = conn.execute(
            """
            SELECT date, group_name, lesson_number, subject, lesson_type, teacher
            FROM lessons WHERE source_url = ?
            """,
            (source_url,),
        ).fetchall()

        old_set = {_lesson_signature(r) for r in old_rows}
        new_set = {_lesson_signature(i) for i in items}
        added_count = len(new_set - old_set)
        removed_count = len(old_set - new_set)

        conn.execute("DELETE FROM lessons WHERE source_url = ?", (source_url,))
        conn.executemany(
            """
            INSERT INTO lessons (
                source_url, date, group_name, lesson_number,
                time_start, time_end, subject, room, lesson_type, teacher,
                meeting_url, meeting_code, meeting_password, raw,
                source_type, source_name
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                (
                    source_url,
                    _normalize_date_str(item["date"]) or item["date"].strip(),
                    item["group"].strip(),
                    int(item["lesson_number"]),
                    item["time_start"],
                    item["time_end"],
                    item["subject"].strip(),
                    item.get("room"),
                    item.get("lesson_type"),
                    normalize_teacher_name(item.get("teacher")),
                    item.get("meeting_url"),
                    item.get("meeting_code"),
                    item.get("meeting_password"),
                    item["raw"],
                    source_type,
                    source_name,
                )
                for item in items
            ],
        )
        # Only portal files go into synced_files (for the change-by-hash
        # dedup the scraper relies on). Manual uploads have their own registry.
        if source_type == SOURCE_PORTAL:
            conn.execute(
                """
                INSERT INTO synced_files (url, sha256, updated_at)
                VALUES (?, ?, CURRENT_TIMESTAMP)
                ON CONFLICT(url) DO UPDATE SET
                    sha256 = excluded.sha256,
                    updated_at = CURRENT_TIMESTAMP
                """,
                (source_url, file_hash),
            )
        conn.execute(
            """
            INSERT INTO change_logs (source_url, added_count, removed_count, warnings_count)
            VALUES (?, ?, ?, ?)
            """,
            (source_url, added_count, removed_count, warnings_count),
        )
        conn.commit()

    return {"added": added_count, "removed": removed_count}


# ---------------------------------------------------------------------------
# Manual file registry
# ---------------------------------------------------------------------------

def add_manual_file(
    original_name: str,
    file_hash: str,
    items: list[dict],
    warnings_count: int = 0,
    note: str | None = None,
) -> dict:
    """Persist a curator-uploaded schedule.

    Returns the new manual file id and the resulting source_url. The lessons
    are written with source_type='manual' so query_lessons prefers them over
    any conflicting portal rows for the same (date, group, lesson_number).
    """
    with get_connection() as conn:
        cur = conn.execute(
            """
            INSERT INTO manual_files
                (original_name, sha256, lesson_count, warnings_count, note)
            VALUES (?, ?, ?, ?, ?)
            """,
            (original_name, file_hash, len(items), warnings_count, note),
        )
        manual_id = cur.lastrowid
        source_url = f"manual://{manual_id}"
        source_name = note or original_name

        # De-dup inside this manual file first (same logic as the portal path).
        seen: set[tuple] = set()
        deduped: list[dict] = []
        for item in items:
            key = _lesson_signature(item)
            if key in seen:
                continue
            seen.add(key)
            deduped.append(item)

        conn.executemany(
            """
            INSERT INTO lessons (
                source_url, date, group_name, lesson_number,
                time_start, time_end, subject, room, lesson_type, teacher,
                meeting_url, meeting_code, meeting_password, raw,
                source_type, source_name
            )
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
            [
                (
                    source_url,
                    _normalize_date_str(item["date"]) or item["date"].strip(),
                    item["group"].strip(),
                    int(item["lesson_number"]),
                    item["time_start"],
                    item["time_end"],
                    item["subject"].strip(),
                    item.get("room"),
                    item.get("lesson_type"),
                    normalize_teacher_name(item.get("teacher")),
                    item.get("meeting_url"),
                    item.get("meeting_code"),
                    item.get("meeting_password"),
                    item["raw"],
                    SOURCE_MANUAL,
                    source_name,
                )
                for item in deduped
            ],
        )
        conn.execute(
            """
            INSERT INTO change_logs (source_url, added_count, removed_count, warnings_count)
            VALUES (?, ?, ?, ?)
            """,
            (source_url, len(deduped), 0, warnings_count),
        )
        conn.commit()

    return {"manual_id": manual_id, "source_url": source_url, "lessons": len(deduped)}


def list_manual_files() -> list[dict]:
    with get_connection() as conn:
        rows = conn.execute(
            """
            SELECT id, original_name, sha256, lesson_count, warnings_count,
                   uploaded_at, note
            FROM manual_files
            ORDER BY id DESC
            """
        ).fetchall()
        return [dict(r) for r in rows]


def delete_manual_file(manual_id: int) -> bool:
    """Remove a manual file and all its lessons. Returns True if a row was
    deleted, False if the id did not exist."""
    source_url = f"manual://{manual_id}"
    with get_connection() as conn:
        cur = conn.execute(
            "DELETE FROM manual_files WHERE id = ?", (manual_id,)
        )
        deleted = cur.rowcount > 0
        if deleted:
            # Capture the actual number of lesson rows removed for the audit
            # log. Using conn.total_changes was wrong: it is a *cumulative*
            # counter of every row this connection has touched (including the
            # manual_files delete above and any earlier writes in the same
            # connection), not the count of lessons removed here.
            lessons_cur = conn.execute(
                "DELETE FROM lessons WHERE source_url = ?", (source_url,)
            )
            removed_count = lessons_cur.rowcount if lessons_cur.rowcount > 0 else 0
            conn.execute(
                """
                INSERT INTO change_logs (source_url, added_count, removed_count, warnings_count)
                VALUES (?, 0, ?, 0)
                """,
                (source_url, removed_count),
            )
        conn.commit()
    return deleted


def list_groups(source_type: str | None = None) -> list[str]:
    """Distinct group codes.

    ``source_type`` filters by source: ``'portal'`` (scraped site),
    ``'manual'`` (curator-uploaded file), or ``None``/``'all'`` (both). The
    manual-overrides-portal shadowing is a query-time rule (see query_lessons)
    and doesn't change which *groups* exist, so listing never drops a group.
    """
    where = ""
    params: list[object] = []
    if source_type and source_type != "all":
        where = "AND source_type = ?"
        params = [source_type]
    with get_connection() as conn:
        rows = conn.execute(
            f"""
            SELECT DISTINCT TRIM(group_name) AS group_name
            FROM lessons
            WHERE TRIM(group_name) != ''
            {where}
            """,
            params,
        ).fetchall()
        groups = [r["group_name"] for r in rows if is_valid_group(r["group_name"])]
        return sorted(groups, key=_ua_sort_key)


def list_teachers(source_type: str | None = None) -> list[str]:
    """Distinct teacher names (normalised). Same source filter semantics as
    ``list_groups``."""
    where = ""
    params: list[object] = []
    if source_type and source_type != "all":
        where = "AND source_type = ?"
        params = [source_type]
    with get_connection() as conn:
        rows = conn.execute(
            f"""
            SELECT DISTINCT TRIM(teacher) AS teacher
            FROM lessons
            WHERE teacher IS NOT NULL AND TRIM(teacher) != ''
            {where}
            """,
            params,
        ).fetchall()
        cleaned = {
            norm
            for r in rows
            if (norm := normalize_teacher_name(r["teacher"])) is not None
            and is_valid_teacher(norm)
        }
        return sorted(cleaned, key=_ua_sort_key)


def query_lessons(
    group: str | None = None,
    teacher: str | None = None,
    date: str | None = None,
    source_type: str | None = None,
) -> list[dict]:
    clauses: list[str] = []
    params: list[object] = []

    if group:
        clauses.append("LOWER(TRIM(group_name)) = LOWER(TRIM(?))")
        params.append(group)

    norm_date = _normalize_date_str(date)
    if norm_date:
        clauses.append("TRIM(date) = ?")
        params.append(norm_date)

    teacher_key = _normalize_search_key(teacher)
    if teacher_key:
        # Pre-filter in SQL to keep rows that have a non-empty teacher. The
        # case-insensitive substring match itself still has to happen in Python
        # because SQLite's built-in LOWER() does not fold Cyrillic letters
        # (it would need the ICU extension, which is rarely available).
        clauses.append(
            "teacher IS NOT NULL AND TRIM(teacher) != ''"
        )

    # Source filter. 'all'/None keeps both sources and applies the
    # manual-overrides-portal dedup below; 'portal'/'manual' restrict to one
    # source and skip the dedup (there's nothing to shadow).
    restrict_source = source_type and source_type != "all"
    if restrict_source:
        clauses.append("source_type = ?")
        params.append(source_type)

    where_sql = f"WHERE {' AND '.join(clauses)}" if clauses else ""
    sql = f"""
        SELECT id, date, group_name, lesson_number, time_start,
               time_end, subject, room, lesson_type, teacher,
               meeting_url, meeting_code, meeting_password,
               source_type, source_name
        FROM lessons
        {where_sql}
        ORDER BY id ASC
    """

    with get_connection() as conn:
        rows = conn.execute(sql, params).fetchall()
        matched_rows: list[sqlite3.Row] = []
        for r in rows:
            if teacher_key:
                row_teacher = r["teacher"]
                if not row_teacher:
                    continue
                if teacher_key not in _normalize_search_key(row_teacher):
                    continue
            matched_rows.append(r)

        # Manual overrides portal: if a (date, group, lesson_number) exists in
        # both source types, keep only the manual row. This implements the
        # "the curator's file is more authoritative than the site" rule. We do
        # this in Python (after the SQL filter) because the dedup key is a
        # composite that the sort below already groups together. When the
        # caller restricted to a single source there's nothing to shadow, so we
        # skip the dedup pass entirely.
        shadowed_keys: set[tuple] = set()
        if restrict_source:
            deduped_rows = matched_rows
        else:
            manual_seen: set[tuple] = set()
            deduped_rows = []
            # First pass: collect manual keys so we can drop conflicting portal rows.
            for r in matched_rows:
                if r["source_type"] == SOURCE_MANUAL:
                    manual_seen.add(
                        (r["date"], r["group_name"], int(r["lesson_number"]))
                    )
            # Second pass: drop portal rows that a manual row shadows, and
            # remember the shadowed keys so the surviving manual row can be
            # flagged "overridden" (UI: 📄🌐 "replaced the site version").
            for r in matched_rows:
                key = (r["date"], r["group_name"], int(r["lesson_number"]))
                if r["source_type"] == SOURCE_PORTAL and key in manual_seen:
                    shadowed_keys.add(key)
                    continue  # portal row shadowed by a manual one
                deduped_rows.append(r)

        deduped_rows.sort(
            key=lambda r: (
                _date_sort_key(r["date"]),
                int(r["lesson_number"]),
                int(r["id"]),
            )
        )

        results = []
        for r in deduped_rows:
            item = sanitize_lesson(
                {
                    # The row id is surfaced so the admin panel can delete a
                    # specific pair (DELETE /api/v1/admin/secure/lessons/{id}).
                    # Public API clients ignore it; sanitize_lesson keeps unknown
                    # keys (it does `out = dict(item)`), so it flows through.
                    "id": r["id"],
                    "date": r["date"],
                    "group": r["group_name"],
                    "lesson_number": r["lesson_number"],
                    "time_start": r["time_start"],
                    "time_end": r["time_end"],
                    "subject": r["subject"],
                    "lesson_type": r["lesson_type"],
                    "teacher": r["teacher"],
                    "room": r["room"],
                    "meeting_url": r["meeting_url"],
                    "meeting_code": r["meeting_code"],
                    "meeting_password": r["meeting_password"],
                    # Surface the source so the UI can badge "from curator".
                    "source_type": r["source_type"],
                    "source_name": r["source_name"],
                    # True when this manual row replaced a portal row for the
                    # same (date, group, pair) — the UI shows a "📄🌐 replaced"
                    # badge and offers "show the site version". False otherwise
                    # (incl. single-source queries, where nothing is shadowed).
                    "overridden": r["source_type"] == SOURCE_MANUAL
                        and (r["date"], r["group_name"], int(r["lesson_number"])) in shadowed_keys,
                }
            )
            if item:
                results.append(item)
        return results


def get_recent_changes(limit: int = 20) -> list[dict]:
    with get_connection() as conn:
        rows = conn.execute(
            """
            SELECT source_url, added_count, removed_count, warnings_count, created_at
            FROM change_logs
            ORDER BY id DESC
            LIMIT ?
            """,
            (limit,),
        ).fetchall()
        return [dict(r) for r in rows]
