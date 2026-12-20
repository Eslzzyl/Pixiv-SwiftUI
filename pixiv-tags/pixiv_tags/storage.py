from __future__ import annotations

import re
import sqlite3
from contextlib import contextmanager
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Iterator, Literal


Language = Literal["zh", "en"]


class ConflictError(ValueError):
    """The requested write used an old revision or an existing name."""


@dataclass(frozen=True, slots=True)
class Observations:
    observations: int
    new_names: tuple[str, ...]


@dataclass(frozen=True, slots=True)
class ImportCounts:
    imported: int
    preserved: int
    skipped: int


class Storage:
    """Synchronous SQLite storage used by the web application.

    Connections are deliberately short lived.  This keeps each operation's
    read/write snapshot independent, which is important when several API
    worker threads share one database file.
    """

    _SCHEMA_VERSION = 1
    _SKIP_RE = re.compile(r"[0-9]+users入り$")
    _LANG_COLUMNS = {
        "zh": ("chinese_translation", "chinese_reviewed", "zh_revision"),
        "en": ("english_translation", "english_reviewed", "en_revision"),
    }

    def __init__(self, path: Path | str):
        self.path = Path(path)
        self._initialized = False

    @staticmethod
    def _observed_at(value: object) -> str | None:
        if not value:
            return None
        text = str(value).strip()
        try:
            parsed = datetime.fromisoformat(text.replace("Z", "+00:00"))
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=timezone.utc)
            return parsed.astimezone(timezone.utc).replace(microsecond=0).isoformat().replace(
                "+00:00", "Z"
            )
        except ValueError:
            return None

    @classmethod
    def _skip(cls, name: str) -> bool:
        return bool(name) and bool(cls._SKIP_RE.search(name))

    @classmethod
    def _language(cls, language: str) -> tuple[str, str, str]:
        try:
            return cls._LANG_COLUMNS[language]
        except KeyError as exc:
            raise ValueError(f"unsupported language: {language}") from exc

    def _connect(self) -> sqlite3.Connection:
        conn = sqlite3.connect(str(self.path), timeout=10.0)
        conn.row_factory = sqlite3.Row
        conn.execute("PRAGMA synchronous=NORMAL")
        return conn

    @contextmanager
    def _connection(self) -> Iterator[sqlite3.Connection]:
        conn = self._connect()
        try:
            yield conn
        finally:
            conn.close()

    def init(self) -> None:
        """Create or migrate the schema in one process-safe transaction."""
        if self._initialized:
            return
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with self._connection() as conn:
            if conn.execute("PRAGMA journal_mode").fetchone()[0] != "wal":
                conn.execute("PRAGMA journal_mode=WAL")
            if conn.execute("PRAGMA user_version").fetchone()[0] == self._SCHEMA_VERSION:
                self._initialized = True
                return
            conn.execute("BEGIN IMMEDIATE")
            try:
                version = conn.execute("PRAGMA user_version").fetchone()[0]
                if version == self._SCHEMA_VERSION:
                    conn.commit()
                    self._initialized = True
                    return
                if version != 0:
                    raise ValueError(f"Unsupported catalog schema version: {version}")
                conn.execute(
                    """
                    CREATE TABLE IF NOT EXISTS pixiv_tags (
                        name TEXT PRIMARY KEY,
                        official_translation TEXT,
                        chinese_translation TEXT DEFAULT '',
                        english_translation TEXT DEFAULT '',
                        frequency INTEGER DEFAULT 0,
                        chinese_reviewed INTEGER DEFAULT 0,
                        english_reviewed INTEGER DEFAULT 0,
                        created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                        updated_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                        zh_revision INTEGER NOT NULL DEFAULT 0,
                        en_revision INTEGER NOT NULL DEFAULT 0,
                        last_seen_at TEXT
                    )
                    """
                )
                columns = {
                    row[1] for row in conn.execute("PRAGMA table_info(pixiv_tags)")
                }
                additions = (
                    ("zh_revision", "INTEGER NOT NULL DEFAULT 0"),
                    ("en_revision", "INTEGER NOT NULL DEFAULT 0"),
                    ("last_seen_at", "TEXT"),
                )
                for name, declaration in additions:
                    if name not in columns:
                        conn.execute(f"ALTER TABLE pixiv_tags ADD COLUMN {name} {declaration}")
                conn.execute("DROP TRIGGER IF EXISTS pixiv_tags_ai")
                conn.execute("DROP TRIGGER IF EXISTS pixiv_tags_ad")
                conn.execute("DROP TRIGGER IF EXISTS pixiv_tags_au")
                conn.execute(
                    "UPDATE pixiv_tags SET frequency = COALESCE(frequency, 0), "
                    "chinese_reviewed = COALESCE(chinese_reviewed, 0), english_reviewed = COALESCE(english_reviewed, 0) "
                    "WHERE frequency IS NULL OR chinese_reviewed IS NULL OR english_reviewed IS NULL"
                )
                conn.execute("DROP INDEX IF EXISTS idx_frequency")
                conn.execute("DROP INDEX IF EXISTS idx_translation")
                conn.execute("CREATE INDEX idx_frequency_name ON pixiv_tags(frequency DESC, name ASC)")
                conn.execute(
                    "CREATE INDEX IF NOT EXISTS idx_chinese_reviewed_freq_name "
                    "ON pixiv_tags(chinese_reviewed, frequency DESC, name ASC)"
                )
                conn.execute(
                    "CREATE INDEX IF NOT EXISTS idx_english_reviewed_freq_name "
                    "ON pixiv_tags(english_reviewed, frequency DESC, name ASC)"
                )
                conn.execute(
                    """
                    CREATE TABLE IF NOT EXISTS pixiv_illust_tags (
                        illust_id INTEGER NOT NULL,
                        tag_name TEXT NOT NULL,
                        PRIMARY KEY (illust_id, tag_name)
                    ) WITHOUT ROWID
                    """
                )
                conn.execute(
                    """
                    CREATE TABLE IF NOT EXISTS pixiv_summary (
                        id INTEGER PRIMARY KEY CHECK (id = 1),
                        total INTEGER NOT NULL DEFAULT 0,
                        zh_reviewed INTEGER NOT NULL DEFAULT 0,
                        en_reviewed INTEGER NOT NULL DEFAULT 0
                    )
                    """
                )
                conn.execute("DELETE FROM pixiv_summary")
                conn.execute(
                    """
                    INSERT INTO pixiv_summary(id, total, zh_reviewed, en_reviewed)
                    SELECT 1, COUNT(*), COALESCE(SUM(chinese_reviewed), 0),
                           COALESCE(SUM(english_reviewed), 0)
                    FROM pixiv_tags
                    WHERE name NOT GLOB '*[0-9]users入り'
                    """
                )
                conn.execute(
                    """
                    CREATE VIRTUAL TABLE IF NOT EXISTS pixiv_tags_fts USING fts5(
                        name, official_translation, chinese_translation,
                        english_translation, content='pixiv_tags', content_rowid='rowid',
                        tokenize='unicode61'
                    )
                    """
                )
                conn.execute(
                    """
                    CREATE TRIGGER pixiv_tags_ai AFTER INSERT ON pixiv_tags BEGIN
                      INSERT INTO pixiv_tags_fts(rowid, name, official_translation,
                        chinese_translation, english_translation)
                      VALUES (new.rowid, new.name, new.official_translation,
                        new.chinese_translation, new.english_translation);
                    END
                    """
                )
                conn.execute(
                    """
                    CREATE TRIGGER pixiv_tags_ad AFTER DELETE ON pixiv_tags BEGIN
                      INSERT INTO pixiv_tags_fts(pixiv_tags_fts, rowid, name,
                        official_translation, chinese_translation, english_translation)
                      VALUES ('delete', old.rowid, old.name, old.official_translation,
                        old.chinese_translation, old.english_translation);
                    END
                    """
                )
                conn.execute(
                    """
                    CREATE TRIGGER pixiv_tags_au
                    AFTER UPDATE OF name, official_translation, chinese_translation,
                        english_translation ON pixiv_tags
                    WHEN old.name IS NOT new.name OR old.official_translation IS NOT new.official_translation
                         OR old.chinese_translation IS NOT new.chinese_translation
                         OR old.english_translation IS NOT new.english_translation BEGIN
                      INSERT INTO pixiv_tags_fts(pixiv_tags_fts, rowid, name,
                        official_translation, chinese_translation, english_translation)
                      VALUES ('delete', old.rowid, old.name, old.official_translation,
                        old.chinese_translation, old.english_translation);
                      INSERT INTO pixiv_tags_fts(rowid, name, official_translation,
                        chinese_translation, english_translation)
                      VALUES (new.rowid, new.name, new.official_translation,
                        new.chinese_translation, new.english_translation);
                    END
                    """
                )
                conn.execute("DROP TRIGGER IF EXISTS pixiv_summary_ai")
                conn.execute("DROP TRIGGER IF EXISTS pixiv_summary_ad")
                conn.execute("DROP TRIGGER IF EXISTS pixiv_summary_au")
                conn.execute(
                    """
                    CREATE TRIGGER pixiv_summary_ai AFTER INSERT ON pixiv_tags
                    WHEN new.name NOT GLOB '*[0-9]users入り' BEGIN
                      UPDATE pixiv_summary
                      SET total = total + 1,
                          zh_reviewed = zh_reviewed + new.chinese_reviewed,
                          en_reviewed = en_reviewed + new.english_reviewed
                      WHERE id = 1;
                    END
                    """
                )
                conn.execute(
                    """
                    CREATE TRIGGER pixiv_summary_ad AFTER DELETE ON pixiv_tags
                    WHEN old.name NOT GLOB '*[0-9]users入り' BEGIN
                      UPDATE pixiv_summary
                      SET total = total - 1,
                          zh_reviewed = zh_reviewed - old.chinese_reviewed,
                          en_reviewed = en_reviewed - old.english_reviewed
                      WHERE id = 1;
                    END
                    """
                )
                conn.execute(
                    """
                    CREATE TRIGGER pixiv_summary_au
                    AFTER UPDATE OF name, chinese_reviewed, english_reviewed ON pixiv_tags
                    WHEN old.name IS NOT new.name OR old.chinese_reviewed IS NOT new.chinese_reviewed
                         OR old.english_reviewed IS NOT new.english_reviewed BEGIN
                      UPDATE pixiv_summary
                      SET total = total
                            + CASE WHEN new.name NOT GLOB '*[0-9]users入り' THEN 1 ELSE 0 END
                            - CASE WHEN old.name NOT GLOB '*[0-9]users入り' THEN 1 ELSE 0 END,
                          zh_reviewed = zh_reviewed
                            + CASE WHEN new.name NOT GLOB '*[0-9]users入り'
                                   THEN new.chinese_reviewed ELSE 0 END
                            - CASE WHEN old.name NOT GLOB '*[0-9]users入り'
                                   THEN old.chinese_reviewed ELSE 0 END,
                          en_reviewed = en_reviewed
                            + CASE WHEN new.name NOT GLOB '*[0-9]users入り'
                                   THEN new.english_reviewed ELSE 0 END
                            - CASE WHEN old.name NOT GLOB '*[0-9]users入り'
                                   THEN old.english_reviewed ELSE 0 END
                      WHERE id = 1;
                    END
                    """
                )
                # A rebuild is safe and makes migration from every old FTS state
                # deterministic, including databases interrupted during import.
                conn.execute("INSERT INTO pixiv_tags_fts(pixiv_tags_fts) VALUES('rebuild')")
                conn.execute(f"PRAGMA user_version={self._SCHEMA_VERSION}")
                conn.commit()
            except Exception:
                conn.rollback()
                raise
        self._initialized = True

    @staticmethod
    def _dict(row: sqlite3.Row) -> dict:
        return {
            "name": row["name"],
            "official_translation": row["official_translation"],
            "chinese_translation": row["chinese_translation"] or "",
            "english_translation": row["english_translation"] or "",
            "frequency": int(row["frequency"] or 0),
            "chinese_reviewed": bool(row["chinese_reviewed"]),
            "english_reviewed": bool(row["english_reviewed"]),
            "zh_revision": int(row["zh_revision"] or 0),
            "en_revision": int(row["en_revision"] or 0),
            "last_seen_at": row["last_seen_at"],
        }

    def find(self, name: str) -> dict | None:
        self.init()
        with self._connection() as conn:
            row = conn.execute("SELECT * FROM pixiv_tags WHERE name = ?", (name,)).fetchone()
            return self._dict(row) if row else None

    def search(self, query: str, limit: int, offset: int) -> list[dict]:
        self.init()
        limit = max(0, int(limit))
        offset = max(0, int(offset))
        with self._connection() as conn:
            if not str(query).strip():
                rows = conn.execute(
                    "SELECT * FROM pixiv_tags WHERE name NOT GLOB '*[0-9]users入り' "
                    "ORDER BY frequency DESC, name ASC LIMIT ? OFFSET ?", (limit, offset)
                ).fetchall()
            else:
                # A quoted FTS phrase prevents punctuation and user input from
                # becoming operators. LIKE supplements unicode61 for CJK
                # substrings inside a single multi-character token.
                phrase = '"' + str(query).replace('"', '""') + '"'
                pattern = f"%{query}%"
                rows = conn.execute(
                    """
                    WITH fts_matches AS (
                        SELECT rowid FROM pixiv_tags_fts
                        WHERE pixiv_tags_fts MATCH ?
                    )
                    SELECT t.* FROM pixiv_tags AS t
                    LEFT JOIN fts_matches AS m ON m.rowid = t.rowid
                    WHERE t.name NOT GLOB '*[0-9]users入り'
                      AND (m.rowid IS NOT NULL
                           OR instr(lower(t.name), lower(?)) > 0
                           OR instr(lower(COALESCE(t.official_translation, '')), lower(?)) > 0
                           OR instr(lower(t.chinese_translation), lower(?)) > 0
                           OR instr(lower(t.english_translation), lower(?)) > 0)
                    ORDER BY CASE WHEN m.rowid IS NOT NULL THEN 0 ELSE 1 END,
                             t.frequency DESC, t.name ASC LIMIT ? OFFSET ?
                    """,
                    (phrase, query, query, query, query, limit, offset),
                ).fetchall()
            return [self._dict(row) for row in rows]

    def summary(self) -> dict[str, int]:
        self.init()
        with self._connection() as conn:
            row = conn.execute(
                "SELECT total, zh_reviewed, en_reviewed FROM pixiv_summary WHERE id = 1"
            ).fetchone()
            return {
                "total": int(row["total"]),
                "zh_reviewed": int(row["zh_reviewed"]),
                "en_reviewed": int(row["en_reviewed"]),
            }

    def review(
        self,
        language: Language,
        current: str | None = None,
        direction: str = "next",
        pending: bool = True,
        skip_western: bool = False,
    ) -> dict | None:
        trans_col, review_col, _ = self._language(language)
        if direction not in {"next", "prev"}:
            raise ValueError("direction must be next or prev")
        self.init()
        with self._connection() as conn:
            conn.execute("BEGIN")
            current_key = None
            if current is not None:
                row = conn.execute(
                    "SELECT frequency, name FROM pixiv_tags WHERE name = ?", (current,)
                ).fetchone()
                if row:
                    current_key = (int(row["frequency"] or 0), row["name"])
            predicates = ["name NOT GLOB '*[0-9]users入り'"]
            args: list[object] = []
            if pending:
                predicates.append(f"{review_col} = 0")
            if skip_western:
                # Legacy on-demand mode excludes only tags made entirely of
                # ASCII letters and digits.  Keep this filter opt-in.
                predicates.append("name GLOB '*[^A-Za-z0-9]*'")
            order = "frequency DESC, name ASC"
            if current_key:
                freq, name = current_key
                if direction == "next":
                    predicates.append("(frequency < ? OR (frequency = ? AND name > ?))")
                    args.extend((freq, freq, name))
                else:
                    predicates.append("(frequency > ? OR (frequency = ? AND name < ?))")
                    args.extend((freq, freq, name))
                    order = "frequency ASC, name DESC"
            sql = f"SELECT * FROM pixiv_tags WHERE {' AND '.join(predicates)} ORDER BY {order} LIMIT 1"
            row = conn.execute(sql, args).fetchone()
            # Legacy all-tag previous navigation wraps to the first item. The
            # on-demand Western-skip action likewise starts over when it runs
            # past the end; ordinary pending navigation remains bounded.
            if row is None and current_key and direction == "prev" and not pending:
                row = conn.execute(
                    "SELECT * FROM pixiv_tags WHERE name NOT GLOB '*[0-9]users入り' "
                    "ORDER BY frequency DESC, name ASC LIMIT 1"
                ).fetchone()
            elif row is None and current_key and direction == "next" and pending and skip_western:
                row = conn.execute(
                    f"SELECT * FROM pixiv_tags WHERE name NOT GLOB '*[0-9]users入り' "
                    f"AND {review_col} = 0 AND name GLOB '*[^A-Za-z0-9]*' "
                    "ORDER BY frequency DESC, name ASC LIMIT 1"
                ).fetchone()
            conn.commit()
            return self._dict(row) if row else None

    def save_review(
        self,
        name: str,
        language: Language,
        translation: str,
        reviewed: bool,
        revision: int,
    ) -> dict | None:
        trans_col, review_col, revision_col = self._language(language)
        self.init()
        with self._connection() as conn:
            conn.execute("BEGIN IMMEDIATE")
            row = conn.execute(
                f"UPDATE pixiv_tags SET {trans_col} = ?, {review_col} = ?, "
                f"{revision_col} = {revision_col} + 1, updated_at = CURRENT_TIMESTAMP "
                f"WHERE name = ? AND {revision_col} = ? RETURNING *",
                (translation, int(reviewed), name, revision),
            ).fetchone()
            if row is None:
                if conn.execute("SELECT 1 FROM pixiv_tags WHERE name = ?", (name,)).fetchone():
                    raise ConflictError("这条译文已有新版本，当前草稿已保留。")
                return None
            conn.commit()
            return self._dict(row)

    def position(self, name: str) -> int | None:
        """Return the one-based position in the complete review ordering."""
        self.init()
        with self._connection() as conn:
            row = conn.execute(
                "SELECT frequency FROM pixiv_tags WHERE name = ? "
                "AND name NOT GLOB '*[0-9]users入り'",
                (name,),
            ).fetchone()
            if row is None:
                return None
            frequency = int(row["frequency"] or 0)
            ahead = conn.execute(
                "SELECT COUNT(*) AS count FROM pixiv_tags "
                "WHERE name NOT GLOB '*[0-9]users入り' "
                "AND (frequency > ? OR (frequency = ? AND name < ?))",
                (frequency, frequency, name),
            ).fetchone()
            return int(ahead["count"]) + 1

    def create(self, name: str, language: Language, translation: str) -> dict:
        trans_col, review_col, revision_col = self._language(language)
        if self._skip(name):
            raise ValueError("收藏数标签由 Pixiv 自动生成，请输入其他标签。")
        self.init()
        with self._connection() as conn:
            conn.execute("BEGIN IMMEDIATE")
            try:
                row = conn.execute(
                    f"INSERT INTO pixiv_tags(name, {trans_col}, {review_col}, {revision_col}) "
                    "VALUES (?, ?, 1, 1) ON CONFLICT(name) DO NOTHING RETURNING *",
                    (name, translation),
                ).fetchone()
                if row is None:
                    raise ConflictError(f"标签「{name}」已存在。")
                conn.commit()
                return self._dict(row)
            except Exception:
                conn.rollback()
                raise

    def record_illusts(self, illusts: list[dict]) -> Observations:
        if not illusts:
            return Observations(0, ())
        self.init()
        inserted = 0
        new_names = []
        changes: dict[str, tuple[int, str | None, str | None]] = {}
        with self._connection() as conn:
            with conn:
                conn.execute("BEGIN IMMEDIATE")
                for illust in illusts:
                    if not isinstance(illust, dict) or illust.get("id") is None:
                        continue
                    illust_id = illust["id"]
                    observed_at = self._observed_at(illust.get("create_date"))
                    for raw_tag in illust.get("tags") or []:
                        if not isinstance(raw_tag, dict):
                            continue
                        name = raw_tag.get("name")
                        if not isinstance(name, str) or not name.strip() or self._skip(name):
                            continue
                        cursor = conn.execute(
                            "INSERT INTO pixiv_illust_tags(illust_id, tag_name) VALUES (?, ?) "
                            "ON CONFLICT(illust_id, tag_name) DO NOTHING",
                            (illust_id, name),
                        )
                        if not cursor.rowcount:
                            continue
                        inserted += 1
                        count, official, latest = changes.get(name, (0, None, None))
                        if observed_at and (latest is None or observed_at > latest):
                            latest = observed_at
                        new_official = raw_tag.get("translated_name")
                        changes[name] = (count + 1, new_official or official, latest)
                for name, (count, official, latest) in changes.items():
                    cursor = conn.execute(
                        "INSERT INTO pixiv_tags(name, frequency, official_translation, last_seen_at) "
                        "VALUES (?, ?, ?, ?) ON CONFLICT(name) DO NOTHING", (name, count, official, latest),
                    )
                    if cursor.rowcount:
                        new_names.append(name)
                        continue
                    conn.execute(
                        """
                        UPDATE pixiv_tags SET frequency = frequency + ?,
                            official_translation = COALESCE(?, official_translation),
                            last_seen_at = CASE WHEN last_seen_at IS NULL OR ? > last_seen_at
                                               THEN ? ELSE last_seen_at END,
                            updated_at = CURRENT_TIMESTAMP
                        WHERE name = ?
                        """, (count, official, latest, latest, name),
                    )
        return Observations(inserted, tuple(new_names))

    def translation_candidates(self, language: Language, limit: int | None) -> list[dict]:
        trans_col, review_col, revision_col = self._language(language)
        self.init()
        with self._connection() as conn:
            rows = conn.execute(
                f"SELECT name, official_translation, frequency, last_seen_at, {revision_col} AS revision "
                "FROM pixiv_tags WHERE name NOT GLOB '*[0-9]users入り' "
                f"AND {review_col} = 0 AND COALESCE({trans_col}, '') = '' "
                "ORDER BY frequency DESC, name ASC LIMIT ?", (-1 if limit is None else limit,),
            )
            return [dict(row) for row in rows]

    def save_suggestion(
        self, name: str, language: Language, translation: str, revision: int
    ) -> bool:
        trans_col, review_col, revision_col = self._language(language)
        self.init()
        with self._connection() as conn:
            conn.execute("BEGIN IMMEDIATE")
            cursor = conn.execute(
                f"UPDATE pixiv_tags SET {trans_col} = ?, {revision_col} = {revision_col} + 1, "
                f"updated_at = CURRENT_TIMESTAMP WHERE name = ? AND {review_col} = 0 "
                f"AND COALESCE({trans_col}, '') = '' AND {revision_col} = ?",
                (translation, name, int(revision)),
            )
            conn.commit()
            return cursor.rowcount == 1

    def import_reviewed(self, entries: list[tuple[str, Language, str]]) -> ImportCounts:
        self.init()
        changed = preserved = skipped = 0
        with self._connection() as conn:
            conn.execute("BEGIN IMMEDIATE")
            try:
                for name, language, translation in entries:
                    trans_col, review_col, revision_col = self._language(language)
                    if self._skip(name) or not translation:
                        skipped += 1
                        continue
                    cursor = conn.execute(
                        f"""
                        INSERT INTO pixiv_tags(name, {trans_col}, {review_col}, {revision_col})
                        VALUES (?, ?, 1, 1)
                        ON CONFLICT(name) DO UPDATE SET
                            {trans_col} = excluded.{trans_col}, {review_col} = 1,
                            {revision_col} = pixiv_tags.{revision_col} + 1, updated_at = CURRENT_TIMESTAMP
                        WHERE pixiv_tags.{review_col} = 0
                        """,
                        (name, translation),
                    )
                    changed += cursor.rowcount
                    preserved += 1 - cursor.rowcount
                conn.commit()
            except Exception:
                conn.rollback()
                raise
        return ImportCounts(changed, preserved, skipped)

    def export_reviewed(self) -> dict[str, dict[str, str]]:
        self.init()
        with self._connection() as conn:
            rows = conn.execute(
                """
                SELECT name, chinese_translation, english_translation,
                       chinese_reviewed, english_reviewed
                FROM pixiv_tags
                WHERE name NOT GLOB '*[0-9]users入り'
                  AND ((chinese_reviewed = 1 AND COALESCE(chinese_translation, '') != '')
                     OR (english_reviewed = 1 AND COALESCE(english_translation, '') != ''))
                ORDER BY name ASC
                """
            ).fetchall()
            result: dict[str, dict[str, str]] = {}
            for row in rows:
                translations: dict[str, str] = {}
                if row["chinese_reviewed"] and row["chinese_translation"]:
                    translations["zh"] = row["chinese_translation"]
                if row["english_reviewed"] and row["english_translation"]:
                    translations["en"] = row["english_translation"]
                if translations:
                    result[row["name"]] = translations
            return result
