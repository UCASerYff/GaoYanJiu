"""Exercise the SQLite portion of upgrade inspection with synthetic files."""

import importlib.util
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from contextlib import closing
from pathlib import Path


script = Path(__file__).resolve().parents[1] / "scripts/upgrade_data.py"
spec = importlib.util.spec_from_file_location("upgrade_data", script)
upgrade = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upgrade)


class SQLiteInspectionTests(unittest.TestCase):
    def test_uncheckpointed_wal_is_rejected_then_clean_database_is_read_in_place(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            db = root / "research # index.sqlite"
            subprocess.run(
                [
                    sys.executable, "-c",
                    "import os, sqlite3, sys\n"
                    "db = sqlite3.connect(sys.argv[1])\n"
                    "db.execute('PRAGMA journal_mode=WAL')\n"
                    "db.execute('PRAGMA wal_autocheckpoint=0')\n"
                    "db.execute('CREATE TABLE fixture (name TEXT)')\n"
                    "db.execute(\"INSERT INTO fixture VALUES ('wal-only')\")\n"
                    "db.commit()\n"
                    "os._exit(0)\n",
                    str(db),
                ],
                check=True,
            )
            Path(str(db) + "-shm").unlink(missing_ok=True)
            self.assertTrue(Path(str(db) + "-wal").is_file())
            before = upgrade.inventory(root)
            with self.assertRaisesRegex(upgrade.SafetyError, "sqlite_wal_checkpoint_required"):
                upgrade.verify_sqlite_databases({"fixture": root}, {"fixture": before})
            self.assertEqual(upgrade.inventory(root), before)
            self.assertFalse(Path(str(db) + "-shm").exists())

            # Only the synthetic writer checkpoints. The inspector still uses a read-only connection.
            with closing(sqlite3.connect(db)) as connection:
                self.assertEqual(connection.execute("SELECT name FROM fixture").fetchall(), [("wal-only",)])
                self.assertEqual(connection.execute("PRAGMA wal_checkpoint(TRUNCATE)").fetchone()[0], 0)
            # Some SQLite builds leave SHM after the synthetic writer closes.
            # Remove that fixture sidecar before testing what the inspector creates.
            Path(str(db) + "-shm").unlink(missing_ok=True)
            before = upgrade.inventory(root)
            self.assertEqual(upgrade.verify_sqlite_databases({"fixture": root}, {"fixture": before}), 1)
            self.assertEqual(upgrade.inventory(root), before)
            self.assertFalse(Path(str(db) + "-shm").exists())

    def test_rollback_recovery_is_left_to_the_application(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary).resolve()
            db = root / "research.sqlite"
            with closing(sqlite3.connect(db)) as connection:
                connection.execute("CREATE TABLE fixture (name TEXT)")
                connection.commit()
            journal = Path(str(db) + "-journal")
            journal.write_bytes(b"\xd9\xd5\x05\xf9\x20\xa1\x63\xd7" + bytes(512))
            before = upgrade.inventory(root)
            with self.assertRaisesRegex(upgrade.SafetyError, "sqlite_rollback_recovery_required"):
                upgrade.verify_sqlite_databases({"fixture": root}, {"fixture": before})
            self.assertEqual(upgrade.inventory(root), before)


if __name__ == "__main__":
    unittest.main()
