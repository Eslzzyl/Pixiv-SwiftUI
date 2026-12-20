import sqlite3
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier

from pixiv_tags.storage import ConflictError, Storage


def artwork(number, date, *names):
    return {"id": number, "create_date": date, "tags": [{"name": name} for name in names]}


class CatalogTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.path = Path(temporary.name) / "tags.db"
        self.storage = Storage(self.path)

    def test_legacy_data_migrates_with_fts_and_review_flags(self):
        with sqlite3.connect(self.path) as conn:
            conn.executescript("""
                CREATE TABLE pixiv_tags (
                    name TEXT PRIMARY KEY, official_translation TEXT,
                    chinese_translation TEXT DEFAULT '', english_translation TEXT DEFAULT '',
                    frequency INTEGER DEFAULT 0, chinese_reviewed INTEGER DEFAULT 0,
                    english_reviewed INTEGER DEFAULT 0, created_at DATETIME DEFAULT CURRENT_TIMESTAMP,
                    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
                );
                CREATE VIRTUAL TABLE pixiv_tags_fts USING fts5(
                    name, official_translation, chinese_translation, english_translation,
                    content='pixiv_tags', content_rowid='rowid', tokenize='unicode61'
                );
                INSERT INTO pixiv_tags (name, official_translation, chinese_translation, frequency, chinese_reviewed)
                    VALUES ('夜空の星', 'Starry sky', '星空', 47, 1);
            """)
        self.storage.init()
        Storage(self.path).init()
        self.assertEqual(self.storage.summary(), {"total": 1, "zh_reviewed": 1, "en_reviewed": 0})
        self.assertEqual(self.storage.export_reviewed(), {"夜空の星": {"zh": "星空"}})
        self.assertEqual(self.storage.search("空の", 5, 0)[0]["frequency"], 47)
        self.assertEqual(self.storage.search("Starry", 5, 0)[0]["name"], "夜空の星")
        migrated = self.storage.find("夜空の星")
        assert migrated is not None
        self.assertIsNone(migrated["last_seen_at"])
        self.storage.record_illusts([artwork(1, "2026-01-01T00:00:00Z", "夜空の星")])
        observed = self.storage.find("夜空の星")
        assert observed is not None
        self.assertEqual(observed["frequency"], 48)
        self.assertEqual(observed["last_seen_at"], "2026-01-01T00:00:00Z")

    def test_wal_reader_gets_committed_snapshot_during_write(self):
        self.storage.init()
        self.assertIsNone(self.storage.create("existing", "en", "Existing")["last_seen_at"])
        with sqlite3.connect(self.path) as writer:
            self.assertEqual(writer.execute("PRAGMA journal_mode").fetchone()[0], "wal")
            writer.execute("BEGIN IMMEDIATE")
            writer.execute("UPDATE pixiv_tags SET frequency = 8 WHERE name = 'existing'")
            snapshot = self.storage.find("existing")
            assert snapshot is not None
            self.assertEqual(snapshot["frequency"], 0)
        committed = self.storage.find("existing")
        assert committed is not None
        self.assertEqual(committed["frequency"], 8)

    def test_concurrent_overlapping_artwork_preserves_count_and_recent_date(self):
        self.storage.init()
        gate = Barrier(2, timeout=5)
        first = [artwork(10, "2026-01-02T12:00:00+09:00", "共通", "50users入り"),
                 artwork(11, "2026-01-01T10:00:00Z", "共通")]
        second = [artwork(10, "2026-01-02T12:00:00+09:00", "共通"),
                  artwork(12, "2026-01-02T01:00:00Z", "共通")]

        def record(batch):
            gate.wait()
            return self.storage.record_illusts(batch)

        with ThreadPoolExecutor(2) as pool:
            batches = list(pool.map(record, (first, second)))
        self.assertEqual(sum(batch.observations for batch in batches), 3)
        self.assertEqual([name for batch in batches for name in batch.new_names], ["共通"])
        restarted = Storage(self.path)
        repeat = restarted.record_illusts(first + second)
        self.assertEqual((repeat.observations, repeat.new_names), (0, ()))
        tag = restarted.find("共通")
        assert tag is not None
        self.assertEqual(tag["frequency"], 3)
        self.assertEqual(tag["last_seen_at"], "2026-01-02T03:00:00Z")
        self.assertEqual(restarted.summary()["total"], 1)

    def test_languages_can_commit_concurrently_and_stale_writer_conflicts(self):
        self.storage.record_illusts([artwork(1, "2026-01-01T00:00:00Z", "猫")])
        original = self.storage.find("猫")
        assert original is not None
        gate = Barrier(2, timeout=5)

        def review(params):
            language, text = params
            gate.wait()
            return self.storage.save_review("猫", language, text, True, original[f"{language}_revision"])

        with ThreadPoolExecutor(2) as pool:
            list(pool.map(review, [("zh", "小猫"), ("en", "Cat")]))
        with self.assertRaises(ConflictError):
            self.storage.save_review("猫", "zh", "旧表单", True, original["zh_revision"])
        self.assertFalse(self.storage.save_suggestion("猫", "en", "Feline", original["en_revision"]))
        counts = self.storage.import_reviewed([("猫", "zh", "导入值"), ("50users入り", "zh", "收藏数")])
        self.assertEqual((counts.imported, counts.preserved, counts.skipped), (0, 1, 1))
        self.assertEqual(self.storage.export_reviewed(), {"猫": {"zh": "小猫", "en": "Cat"}})
        self.assertEqual(self.storage.summary(), {"total": 1, "zh_reviewed": 1, "en_reviewed": 1})

    def test_literal_metacharacters_and_review_navigation(self):
        self.storage.record_illusts([artwork(1, "2026-01-01T00:00:00Z", 'a"%_b', "ab", "赤い猫", "青い猫", "ASCII")])
        self.assertEqual([row["name"] for row in self.storage.search('"%_', 10, 0)], ['a"%_b'])
        first = self.storage.review("zh", pending=True, skip_western=True)
        assert first is not None
        self.assertEqual(first["name"], 'a"%_b')
        start = self.storage.review("zh", first["name"], "next", True, True)
        assert start is not None
        self.storage.save_review(start["name"], "zh", "译文", True, start["zh_revision"])
        following = self.storage.review("zh", start["name"], "next", True, True)
        assert following is not None
        self.assertEqual({start["name"], following["name"]}, {"赤い猫", "青い猫"})
        previous = self.storage.review("zh", following["name"], "prev", True, True)
        assert previous is not None
        self.assertEqual(previous["name"], 'a"%_b')

    def test_review_skip_western_is_opt_in_and_position_uses_legacy_order(self):
        self.storage.record_illusts([
            artwork(1, "2026-01-01T00:00:00Z", "ASCII", "猫"),
            artwork(2, "2026-01-01T00:00:00Z", "50users入り"),
        ])
        all_first = self.storage.review("zh", pending=True, skip_western=False)
        assert all_first is not None
        self.assertEqual(all_first["name"], "ASCII")
        skipped_first = self.storage.review("zh", pending=True, skip_western=True)
        assert skipped_first is not None
        self.assertEqual(skipped_first["name"], "猫")
        self.assertEqual(self.storage.position("ASCII"), 1)
        self.assertEqual(self.storage.position("猫"), 2)
        self.assertIsNone(self.storage.position("50users入り"))
