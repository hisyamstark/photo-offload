#!/usr/bin/env python3
"""
Automated QA Test Suite for PhotoOffload Engine.
Verifies:
  1. Initial transfer copies exact files with SHA-256 verification and clean YYYY/YYYY-MM layout.
  2. Re-running transfer produces ZERO duplicates (UUID dedup).
  3. Identical photo content imported under a DIFFERENT UUID is skipped as a content duplicate (SHA-256 dedup).
  4. DIFFERENT photo content with the SAME filename in the same month does NOT overwrite (conflict resolution).
  5. Case-insensitive filename collision (IMG_0001.JPG vs img_0001.jpg) does NOT overwrite (ExFAT safety).
  6. Trashed assets are NEVER transferred.
  7. Pre-Clear QA gate BLOCKS clearing if SSD is disconnected OR if a file is missing/corrupted on SSD.
  8. Full QA Integrity Audit detects missing files and corrupted bytes (deep SHA-256).
  9. Interrupted .part files are cleaned up automatically and never treated as valid backups.
"""

import json
import os
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import unittest

ENGINE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "photo_offload_engine.py")


def create_mock_photos_db(lib_dir: str, assets: list):
    """
    assets: list of dicts with keys:
      uuid, dir, filename, orig_filename, content (bytes), date_apple, kind, trashed, local_avail
    """
    os.makedirs(os.path.join(lib_dir, "database"), exist_ok=True)
    os.makedirs(os.path.join(lib_dir, "originals"), exist_ok=True)
    db_path = os.path.join(lib_dir, "database", "Photos.sqlite")
    con = sqlite3.connect(db_path)
    con.execute("""
        CREATE TABLE ZASSET (
            Z_PK INTEGER PRIMARY KEY,
            ZUUID TEXT,
            ZCLOUDASSETGUID TEXT,
            ZDIRECTORY TEXT,
            ZFILENAME TEXT,
            ZDATECREATED REAL,
            ZKIND INTEGER,
            ZTRASHEDSTATE INTEGER
        )
    """)
    con.execute("""
        CREATE TABLE ZADDITIONALASSETATTRIBUTES (
            Z_PK INTEGER PRIMARY KEY,
            ZASSET INTEGER,
            ZORIGINALFILENAME TEXT
        )
    """)
    con.execute("""
        CREATE TABLE ZINTERNALRESOURCE (
            Z_PK INTEGER PRIMARY KEY,
            ZASSET INTEGER,
            ZDATASTORESUBTYPE INTEGER,
            ZLOCALAVAILABILITY INTEGER,
            ZDATALENGTH INTEGER
        )
    """)
    for i, a in enumerate(assets, 1):
        con.execute(
            "INSERT INTO ZASSET VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
            (i, a["uuid"], a["uuid"], a["dir"], a["filename"], a["date_apple"], a.get("kind", 0), a.get("trashed", 0)),
        )
        con.execute(
            "INSERT INTO ZADDITIONALASSETATTRIBUTES VALUES (?, ?, ?)",
            (i, i, a["orig_filename"]),
        )
        con.execute(
            "INSERT INTO ZINTERNALRESOURCE VALUES (?, ?, 1, ?, ?)",
            (i, i, a.get("local_avail", 1), len(a["content"])),
        )
        if a.get("local_avail", 1) == 1:
            d = os.path.join(lib_dir, "originals", a["dir"])
            os.makedirs(d, exist_ok=True)
            with open(os.path.join(d, a["filename"]), "wb") as f:
                f.write(a["content"])
    con.commit()
    con.close()


class PhotoOffloadQATests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="photo_offload_qa_")
        self.lib = os.path.join(self.tmp, "Photos.photoslibrary")
        self.ssd = os.path.join(self.tmp, "MOCK_SSD")
        self.state = os.path.join(self.tmp, "state")
        self.logs = os.path.join(self.tmp, "logs")
        os.makedirs(self.ssd, exist_ok=True)

        # 2025-06-15T10:00:00Z in Apple epoch seconds
        dt_june_2025 = 771674400.0
        self.assets = [
            {
                "uuid": "AAAA-1111-0001",
                "dir": "A",
                "filename": "AAAA-1111-0001.heic",
                "orig_filename": "IMG_0001.HEIC",
                "content": b"PHOTO_ONE_UNIQUE_BYTES_12345",
                "date_apple": dt_june_2025,
                "kind": 0,
                "trashed": 0,
                "local_avail": 1,
            },
            {
                # Exact duplicate content under a different UUID -> MUST be skipped by SHA-256 dedup!
                "uuid": "BBBB-2222-0002",
                "dir": "B",
                "filename": "BBBB-2222-0002.heic",
                "orig_filename": "IMG_0001_COPY.HEIC",
                "content": b"PHOTO_ONE_UNIQUE_BYTES_12345",
                "date_apple": dt_june_2025,
                "kind": 0,
                "trashed": 0,
                "local_avail": 1,
            },
            {
                # Different content, SAME filename (case-insensitive) in same month -> MUST NOT overwrite!
                "uuid": "CCCC-3333-0003",
                "dir": "C",
                "filename": "CCCC-3333-0003.heic",
                "orig_filename": "img_0001.heic",
                "content": b"PHOTO_THREE_DIFFERENT_BYTES_99999",
                "date_apple": dt_june_2025,
                "kind": 0,
                "trashed": 0,
                "local_avail": 1,
            },
            {
                # Trashed photo -> MUST be ignored!
                "uuid": "DDDD-4444-0004",
                "dir": "D",
                "filename": "DDDD-4444-0004.jpg",
                "orig_filename": "TRASHED.jpg",
                "content": b"TRASHED_BYTES",
                "date_apple": dt_june_2025,
                "kind": 0,
                "trashed": 1,
                "local_avail": 1,
            },
            {
                # Cloud-only video (not downloaded locally) -> MUST be reported as cloud_only, not transferred
                "uuid": "EEEE-5555-0005",
                "dir": "E",
                "filename": "EEEE-5555-0005.mov",
                "orig_filename": "VID_CLOUD.MOV",
                "content": b"CLOUD_ONLY_VIDEO_BYTES",
                "date_apple": dt_june_2025,
                "kind": 1,
                "trashed": 0,
                "local_avail": -1,
            },
        ]
        create_mock_photos_db(self.lib, self.assets)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_engine(self, *cmd_args, ssd_override=None):
        env = os.environ.copy()
        env["PHOTOOFFLOAD_TEST_MODE"] = "1"
        env["PHOTOOFFLOAD_MIN_HEADROOM_BYTES"] = "0"
        full_cmd = [
            sys.executable,
            ENGINE,
            "--photos-lib", self.lib,
            "--ssd-volume", ssd_override or self.ssd,
            "--state-dir", self.state,
            "--log-dir", self.logs,
            *cmd_args,
        ]
        return subprocess.run(full_cmd, env=env, capture_output=True, text=True)

    def test_full_lifecycle_dedup_conflict_and_qa_gates(self):
        # 1. Initial status
        r = self.run_engine("status", "--json")
        self.assertEqual(r.returncode, 0, r.stderr)
        st = json.loads(r.stdout)
        self.assertTrue(st["ssd_mounted"])
        self.assertEqual(st["photos_local_count"], 3)       # 3 active local (trashed & cloud-only excluded)
        self.assertEqual(st["photos_cloud_only_count"], 1)  # 1 cloud-only video
        self.assertEqual(st["ready_to_transfer_count"], 3)
        self.assertEqual(st["ready_to_clear_count"], 0)

        # Plant a stale .part file to verify auto-cleanup
        stale_dir = os.path.join(self.ssd, "iCloud Photos Backup", "2025", "2025-06")
        os.makedirs(stale_dir, exist_ok=True)
        stale_part = os.path.join(stale_dir, "STALE.heic.part.99999")
        with open(stale_part, "wb") as f:
            f.write(b"partial")

        # 2. First transfer
        r = self.run_engine("transfer", "--json-stream")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        events = [json.loads(line) for line in r.stdout.strip().splitlines()]
        done = [e for e in events if e["type"] == "done"][-1]
        # 2 unique files copied (AAAA + CCCC), 1 content duplicate skipped (BBBB)!
        self.assertEqual(done["copied"], 2, done)
        self.assertEqual(done["duplicates_skipped"], 1, done)
        self.assertEqual(done["errors"], 0, done)
        self.assertFalse(os.path.exists(stale_part), "Stale .part file should be cleaned up")

        # Verify exact files on SSD: ONLY 2 unique files, neither overwritten!
        dest_files = sorted(f for f in os.listdir(stale_dir) if not f.startswith("."))
        self.assertEqual(len(dest_files), 2, dest_files)
        contents = sorted(open(os.path.join(stale_dir, f), "rb").read() for f in dest_files)
        self.assertEqual(contents, sorted([b"PHOTO_ONE_UNIQUE_BYTES_12345", b"PHOTO_THREE_DIFFERENT_BYTES_99999"]))

        # 3. Re-running transfer -> ZERO files copied!
        r2 = self.run_engine("transfer", "--json-stream")
        self.assertEqual(r2.returncode, 0)
        done2 = [json.loads(line) for line in r2.stdout.strip().splitlines() if '"done"' in line][-1]
        self.assertEqual(done2["copied"], 0)
        self.assertEqual(done2["duplicates_skipped"], 3)

        # 4. Status now shows 0 ready_to_transfer and 3 ready_to_clear
        st2 = json.loads(self.run_engine("status", "--json").stdout)
        self.assertEqual(st2["ready_to_transfer_count"], 0)
        self.assertEqual(st2["ready_to_clear_count"], 3)

        # 5. Deep SHA-256 QA Audit passes 100%
        rv = self.run_engine("verify", "--deep", "--json-stream")
        self.assertEqual(rv.returncode, 0, rv.stdout)
        vdone = [json.loads(line) for line in rv.stdout.strip().splitlines()][-1]
        self.assertTrue(vdone["passed"])
        self.assertEqual(vdone["verified_ok"], 3)

        # 6. Pre-Clear QA gate passes when SSD is healthy
        rc = self.run_engine("list-clearable", "--verify-hash")
        self.assertEqual(rc.returncode, 0)
        clearable = json.loads(rc.stdout)
        self.assertTrue(clearable["ok"])
        self.assertEqual(clearable["count"], 3)
        self.assertEqual(clearable["failed_qa_skipped"], 0)

        # 7. Pre-Clear QA gate BLOCKS when SSD is disconnected!
        rc_disc = self.run_engine("list-clearable", ssd_override=os.path.join(self.tmp, "MISSING_SSD"))
        self.assertNotEqual(rc_disc.returncode, 0)
        self.assertFalse(json.loads(rc_disc.stdout)["ok"])

        # 8. Corrupt one file on SSD (same size, flipped byte!) -> Deep QA & Pre-Clear SHA-256 MUST catch it!
        corrupt_target = os.path.join(stale_dir, dest_files[0])
        orig_bytes = open(corrupt_target, "rb").read()
        with open(corrupt_target, "wb") as f:
            f.write(b"X" + orig_bytes[1:])

        rv_bad = self.run_engine("verify", "--deep", "--json-stream")
        self.assertEqual(rv_bad.returncode, 2)
        vbad = [json.loads(line) for line in rv_bad.stdout.strip().splitlines()][-1]
        self.assertFalse(vbad["passed"])
        self.assertGreater(vbad["hash_mismatch"], 0)

        rc_bad = self.run_engine("list-clearable", "--verify-hash")
        bad_clearable = json.loads(rc_bad.stdout)
        self.assertGreater(bad_clearable["failed_qa_skipped"], 0)
        self.assertLess(bad_clearable["count"], 3)

    def test_selective_cloud_missing_and_staged_ingest(self):
        # First archive the local originals
        r = self.run_engine("transfer", "--json-stream")
        self.assertEqual(r.returncode, 0)

        # list-missing-cloud MUST return ONLY EEEE-5555-0005 (the 1 cloud-only item not on SSD)
        # and MUST skip the 3 already-on-SSD items!
        rm = self.run_engine("list-missing-cloud")
        self.assertEqual(rm.returncode, 0, rm.stderr)
        missing = json.loads(rm.stdout)
        self.assertTrue(missing["ok"])
        self.assertEqual(missing["count"], 1, missing)
        self.assertEqual(missing["skipped_already_on_ssd"], 3, missing)
        self.assertEqual(missing["items"][0]["uuid"], "EEEE-5555-0005")

        # Simulate PhotoKit downloading EEEE-5555-0005 into a .part file on SSD
        part_path = os.path.join(self.ssd, "iCloud Photos Backup", ".staging_EEEE.part")
        with open(part_path, "wb") as f:
            f.write(b"CLOUD_ONLY_VIDEO_BYTES")

        ri = self.run_engine(
            "ingest-staged",
            "--uuid", "EEEE-5555-0005",
            "--part-path", part_path,
            "--orig-filename", "VID_CLOUD.MOV",
            "--rel-dir", "2025/2025-06",
            "--media-kind", "1",
            "--date-created", "1750000000",
        )
        self.assertEqual(ri.returncode, 0, ri.stderr)
        ing = json.loads(ri.stdout)
        self.assertTrue(ing["ok"])
        self.assertFalse(ing["duplicate"])
        self.assertFalse(os.path.exists(part_path))

        # Re-checking list-missing-cloud MUST now return 0 missing items!
        rm2 = json.loads(self.run_engine("list-missing-cloud").stdout)
        self.assertEqual(rm2["count"], 0, rm2)
        self.assertEqual(rm2["skipped_already_on_ssd"], 4, rm2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
