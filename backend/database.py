import sqlite3
import json
from pathlib import Path
from parser import normalize_teacher_name
from quality import is_valid_group, is_valid_teacher, sanitize_lesson

DB_PATH = Path("data/schedule.db")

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
        """
        CREATE TABLE IF NOT EXISTS schedule_change_events (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            group_name TEXT NOT NULL,
            date TEXT NOT NULL,
            lesson_number INTEGER NOT NULL,
            action TEXT NOT NULL,
            before_json TEXT,
            after_json TEXT,
            created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
        )
        """
    )
    conn.execute("CREATE INDEX IF NOT EXISTS idx_schedule_change_events_group ON schedule_change_events(group_name, id DESC)")
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS push_subscriptions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            endpoint TEXT NOT NULL UNIQUE,
            subscription_json TEXT NOT NULL,
            group_name TEXT NOT NULL,
            created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
            updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
        )
        """
    )
    conn.execute("CREATE INDEX IF NOT EXISTS idx_push_subscriptions_group ON push_subscriptions(group_name)")
    conn.execute(
        """CREATE TABLE IF NOT EXISTS zoom_proposals (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            group_name TEXT NOT NULL, date TEXT NOT NULL, lesson_number INTEGER NOT NULL,
            meeting_url TEXT NOT NULL, meeting_code TEXT, meeting_password TEXT,
            note TEXT, status TEXT NOT NULL DEFAULT 'pending',
            created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
            reviewed_at TEXT, reviewed_by TEXT
        )"""
    )
    conn.execute("CREATE INDEX IF NOT EXISTS idx_zoom_proposals_status ON zoom_proposals(status, id DESC)")
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_lessons_group_date ON lessons(group_name, date)"
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_lessons_teacher ON lessons(teacher)"
    )
    conn.execute(
        "CREATE INDEX IF NOT EXISTS idx_lessons_teacher_date ON lessons(teacher, date)"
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
        # Deduplicate the complete candidate set BEFORE teacher filtering.
        # Otherwise a portal row can leak through when a manual override
        # changes the teacher name and the old teacher is searched.
        matched_rows: list[sqlite3.Row] = list(rows)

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

        if teacher_key:
            deduped_rows = [
                r for r in deduped_rows
                if r["teacher"]
                and teacher_key in _normalize_search_key(r["teacher"])
            ]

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


def save_push_subscription(endpoint: str, subscription_json: str, group_name: str) -> None:
    with get_connection() as conn:
        conn.execute(
            """INSERT INTO push_subscriptions(endpoint, subscription_json, group_name)
               VALUES (?, ?, ?)
               ON CONFLICT(endpoint) DO UPDATE SET
                 subscription_json=excluded.subscription_json,
                 group_name=excluded.group_name, updated_at=CURRENT_TIMESTAMP""",
            (endpoint, subscription_json, group_name),
        )
        conn.commit()

def delete_push_subscription(endpoint: str) -> bool:
    with get_connection() as conn:
        cur = conn.execute("DELETE FROM push_subscriptions WHERE endpoint = ?", (endpoint,))
        conn.commit()
        return cur.rowcount > 0

def get_push_subscriptions(group_name: str | None = None) -> list[dict]:
    with get_connection() as conn:
        if group_name is None:
            rows = conn.execute("SELECT * FROM push_subscriptions ORDER BY id").fetchall()
        else:
            rows = conn.execute("SELECT * FROM push_subscriptions WHERE LOWER(group_name)=LOWER(?) ORDER BY id", (group_name,)).fetchall()
        return [dict(row) for row in rows]

def count_push_subscriptions() -> int:
    with get_connection() as conn:
        return int(conn.execute("SELECT COUNT(*) FROM push_subscriptions").fetchone()[0])


def record_schedule_change_events(changes: list[dict]) -> int:
    if not changes:
        return 0
    with get_connection() as conn:
        conn.executemany(
            """INSERT INTO schedule_change_events
               (group_name, date, lesson_number, action, before_json, after_json)
               VALUES (?, ?, ?, ?, ?, ?)""",
            [
                (item["group"], item["date"], int(item["lesson_number"]), item["action"],
                 json.dumps(item.get("before"), ensure_ascii=False),
                 json.dumps(item.get("after"), ensure_ascii=False))
                for item in changes
            ],
        )
        conn.commit()
    return len(changes)

def get_recent_schedule_change_events(limit: int = 30) -> list[dict]:
    with get_connection() as conn:
        rows = conn.execute(
            """SELECT id, group_name, date, lesson_number, action, before_json, after_json, created_at
               FROM schedule_change_events ORDER BY id DESC LIMIT ?""",
            (limit,),
        ).fetchall()
    result = []
    for row in rows:
        item = dict(row)
        item["before"] = json.loads(item.pop("before_json")) if item.get("before_json") else None
        item["after"] = json.loads(item.pop("after_json")) if item.get("after_json") else None
        result.append(item)
    return result


def create_zoom_proposal(group_name: str, date: str, lesson_number: int, meeting_url: str, meeting_code: str | None = None, meeting_password: str | None = None, note: str | None = None) -> int:
    with get_connection() as conn:
        cur = conn.execute(
            "INSERT INTO zoom_proposals(group_name,date,lesson_number,meeting_url,meeting_code,meeting_password,note) VALUES (?,?,?,?,?,?,?)",
            (group_name, date, lesson_number, meeting_url, meeting_code, meeting_password, note),
        )
        conn.commit()
        return int(cur.lastrowid)

def list_zoom_proposals(status: str | None = None, group_name: str | None = None, limit: int = 100) -> list[dict]:
    sql = "SELECT id,group_name,date,lesson_number,meeting_url,meeting_code,meeting_password,note,status,created_at,reviewed_at,reviewed_by FROM zoom_proposals WHERE 1=1"
    args: list = []
    if status:
        sql += " AND status=?"; args.append(status)
    if group_name:
        sql += " AND LOWER(group_name)=LOWER(?)"; args.append(group_name)
    sql += " ORDER BY id DESC LIMIT ?"; args.append(max(1,min(int(limit),200)))
    with get_connection() as conn:
        return [dict(r) for r in conn.execute(sql,args).fetchall()]

def review_zoom_proposal(proposal_id: int, status: str, reviewer: str) -> bool:
    if status not in {"approved", "rejected"}: return False
    with get_connection() as conn:
        cur=conn.execute("UPDATE zoom_proposals SET status=?, reviewed_at=CURRENT_TIMESTAMP, reviewed_by=? WHERE id=? AND status='pending'",(status,reviewer,proposal_id))
        conn.commit(); return cur.rowcount == 1

def delete_zoom_proposal(proposal_id: int) -> bool:
    with get_connection() as conn:
        cur=conn.execute("DELETE FROM zoom_proposals WHERE id=?",(proposal_id,)); conn.commit(); return cur.rowcount == 1
