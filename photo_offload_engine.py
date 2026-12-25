#!/usr/bin/env python3
"""
PhotoOffload Engine — Zero-duplicate, SHA-256 verified iCloud Photos -> External SSD archiver.

Commands:
  status [--json]                     Show live Mac, SSD, iCloud Photos, and archive metrics.
  index-existing [--verify-hash]      Seed manifest from already-copied SSD files with QA verification.
  transfer [--dry-run] [--json-stream] Transfer ONLY new local originals not yet in SSD archive.
  list-clearable [--verify-hash]      Run mandatory Pre-Clear QA gate and output verified PhotoKit IDs.
  mark-cleared --uuids-file PATH      Record cleared UUIDs in manifest & audit log.
  verify [--deep]                     Audit every manifest record against files on SSD.
"""

from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import os
import re
import shutil
import sqlite3
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Set, Tuple

# Default paths (overridable via env vars for isolated QA tests)
DEFAULT_PHOTOS_LIB = os.environ.get(
    "PHOTOOFFLOAD_PHOTOS_LIB",
    os.path.expanduser("~/Pictures/Photos Library.photoslibrary"),
)
DEFAULT_SSD_VOLUME = os.environ.get(
    "PHOTOOFFLOAD_SSD_VOLUME",
    "/Volumes/ExternalSSD",
)
DEFAULT_BACKUP_SUBDIR = os.environ.get(
    "PHOTOOFFLOAD_BACKUP_SUBDIR",
    "iCloud Photos Backup",
)
DEFAULT_STATE_DIR = os.environ.get(
    "PHOTOOFFLOAD_STATE_DIR",
    os.path.expanduser("~/PhotoOffload/state"),
)
DEFAULT_LOG_DIR = os.environ.get(
    "PHOTOOFFLOAD_LOG_DIR",
    os.path.expanduser("~/PhotoOffload/logs"),
)

MANIFEST_FILENAME = ".photo_offload_manifest.sqlite"
MIN_SSD_HEADROOM_BYTES = int(os.environ.get("PHOTOOFFLOAD_MIN_HEADROOM_BYTES", str(2 * 1024**3)))  # 2 GB
HASH_CHUNK_BYTES = 1024 * 1024  # 1 MiB
APPLE_EPOCH = datetime.datetime(2001, 1, 1, tzinfo=datetime.timezone.utc)
LOCAL_TZ = datetime.datetime.now().astimezone().tzinfo or datetime.timezone.utc
ILLEGAL_EXFAT_RE = re.compile(r'[<>:"/\\|?*\x00-\x1f]')


@dataclass
class LocalAsset:
    asset_uuid: str
    cloud_guid: Optional[str]
    rel_orig_path: str
    src_path: str
    original_filename: str
    date_created_apple: Optional[float]
    media_kind: int  # 0=photo, 1=video
    file_size: int


def now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")


def sanitize_filename(name: str) -> str:
    cleaned = ILLEGAL_EXFAT_RE.sub("_", name).strip(" .")
    return cleaned or "unnamed"


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            chunk = f.read(HASH_CHUNK_BYTES)
            if not chunk:
                break
            h.update(chunk)
    return h.hexdigest()


def is_ssd_mounted(ssd_volume: str) -> bool:
    # Support fake directories during unit tests when PHOTOOFFLOAD_TEST_MODE=1
    if os.environ.get("PHOTOOFFLOAD_TEST_MODE") == "1":
        return os.path.isdir(ssd_volume)
    return os.path.ismount(ssd_volume) and os.path.isdir(ssd_volume)


def get_disk_usage(path: str) -> Tuple[int, int, int]:
    st = os.statvfs(path)
    total = st.f_blocks * st.f_frsize
    avail = st.f_bavail * st.f_frsize
    used = total - (st.f_bfree * st.f_frsize)
    return total, used, avail


def get_power_source() -> str:
    try:
        out = subprocess.check_output(["pmset", "-g", "batt"], text=True, timeout=2)
        if "AC Power" in out:
            return "AC Power"
        if "Battery Power" in out:
            return "Battery Power"
    except Exception:
        pass
    return "Unknown"


def init_manifest_db(db_path: str) -> sqlite3.Connection:
    os.makedirs(os.path.dirname(db_path), exist_ok=True)
    con = sqlite3.connect(db_path, timeout=30.0)
    con.execute("PRAGMA journal_mode=WAL")
    con.execute("PRAGMA synchronous=FULL")
    con.execute("""
        CREATE TABLE IF NOT EXISTS archived_assets (
            asset_uuid TEXT PRIMARY KEY,
            cloud_guid TEXT,
            sha256 TEXT NOT NULL,
            file_size INTEGER NOT NULL,
            original_filename TEXT NOT NULL,
            rel_dest_path TEXT NOT NULL,
            media_kind INTEGER NOT NULL DEFAULT 0,
            date_created REAL,
            archived_at TEXT NOT NULL,
            verified_at TEXT NOT NULL,
            cleared_from_photos INTEGER NOT NULL DEFAULT 0,
            cleared_at TEXT
        )
    """)
    con.execute("CREATE INDEX IF NOT EXISTS idx_archived_sha256 ON archived_assets(sha256)")
    con.execute("CREATE INDEX IF NOT EXISTS idx_archived_dest ON archived_assets(rel_dest_path)")
    con.execute("""
        CREATE TABLE IF NOT EXISTS run_history (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            run_type TEXT NOT NULL,
            started_at TEXT NOT NULL,
            finished_at TEXT,
            items_processed INTEGER DEFAULT 0,
            bytes_processed INTEGER DEFAULT 0,
            duplicates_skipped INTEGER DEFAULT 0,
            errors INTEGER DEFAULT 0,
            notes TEXT
        )
    """)
    con.commit()
    return con


def manifest_paths(ssd_volume: str, backup_subdir: str, state_dir: str) -> Tuple[str, str]:
    ssd_manifest = os.path.join(ssd_volume, backup_subdir, MANIFEST_FILENAME)
    local_manifest = os.path.join(state_dir, "manifest.sqlite")
    return ssd_manifest, local_manifest


def sync_manifests(ssd_volume: str, backup_subdir: str, state_dir: str) -> str:
    """
    Ensure SSD manifest and local mirror manifest are synchronized (union merge by asset_uuid).
    Returns the primary manifest path to use.
    """
    ssd_manifest, local_manifest = manifest_paths(ssd_volume, backup_subdir, state_dir)
    os.makedirs(state_dir, exist_ok=True)

    if not is_ssd_mounted(ssd_volume):
        con = init_manifest_db(local_manifest)
        con.close()
        return local_manifest

    os.makedirs(os.path.dirname(ssd_manifest), exist_ok=True)
    con_ssd = init_manifest_db(ssd_manifest)
    con_loc = init_manifest_db(local_manifest)

    # Merge any rows present in local into SSD, and vice-versa
    cols = (
        "asset_uuid, cloud_guid, sha256, file_size, original_filename, rel_dest_path, "
        "media_kind, date_created, archived_at, verified_at, cleared_from_photos, cleared_at"
    )
    loc_rows = con_loc.execute(f"SELECT {cols} FROM archived_assets").fetchall()
    ssd_rows = con_ssd.execute(f"SELECT {cols} FROM archived_assets").fetchall()

    loc_map = {r[0]: r for r in loc_rows}
    ssd_map = {r[0]: r for r in ssd_rows}

    to_ssd = [r for k, r in loc_map.items() if k not in ssd_map]
    to_loc = [r for k, r in ssd_map.items() if k not in loc_map]

    # Also propagate cleared_from_photos=1 updates
    for k in set(loc_map.keys()) & set(ssd_map.keys()):
        if loc_map[k][10] and not ssd_map[k][10]:
            con_ssd.execute(
                "UPDATE archived_assets SET cleared_from_photos=1, cleared_at=? WHERE asset_uuid=?",
                (loc_map[k][11], k),
            )
        elif ssd_map[k][10] and not loc_map[k][10]:
            con_loc.execute(
                "UPDATE archived_assets SET cleared_from_photos=1, cleared_at=? WHERE asset_uuid=?",
                (ssd_map[k][11], k),
            )

    placeholders = ",".join(["?"] * 12)
    if to_ssd:
        con_ssd.executemany(
            f"INSERT OR IGNORE INTO archived_assets ({cols}) VALUES ({placeholders})",
            to_ssd,
        )
    if to_loc:
        con_loc.executemany(
            f"INSERT OR IGNORE INTO archived_assets ({cols}) VALUES ({placeholders})",
            to_loc,
        )

    con_ssd.commit()
    con_loc.commit()
    con_ssd.close()
    con_loc.close()
    return ssd_manifest


def mirror_ssd_to_local(ssd_volume: str, backup_subdir: str, state_dir: str) -> None:
    if is_ssd_mounted(ssd_volume):
        sync_manifests(ssd_volume, backup_subdir, state_dir)


def read_photos_library(photos_lib: str) -> Tuple[List[LocalAsset], Dict[str, int]]:
    """
    Read Photos.sqlite (strictly read-only) and return:
      1. List of active LocalAssets whose original file physically exists on disk.
      2. Summary counts dict (total_active, cloud_only_count, cloud_only_bytes, local_count, local_bytes).
    """
    db_path = os.path.join(photos_lib, "database", "Photos.sqlite")
    orig_dir = os.path.join(photos_lib, "originals")
    if not os.path.exists(db_path):
        raise FileNotFoundError(f"Photos database not found at {db_path}")

    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=15.0)
    cur = con.cursor()

    cur.execute("""
        SELECT a.ZUUID, a.ZCLOUDASSETGUID, a.ZDIRECTORY, a.ZFILENAME,
               attr.ZORIGINALFILENAME, a.ZDATECREATED, a.ZKIND
        FROM ZASSET a
        LEFT JOIN ZADDITIONALASSETATTRIBUTES attr ON attr.ZASSET = a.Z_PK
        WHERE a.ZTRASHEDSTATE = 0
    """)
    assets_rows = cur.fetchall()

    # Query cloud-only original counts/sizes
    cur.execute("""
        SELECT COUNT(*), COALESCE(SUM(r.ZDATALENGTH), 0)
        FROM ZINTERNALRESOURCE r
        JOIN ZASSET a ON r.ZASSET = a.Z_PK
        WHERE a.ZTRASHEDSTATE = 0 AND r.ZDATASTORESUBTYPE = 1 AND r.ZLOCALAVAILABILITY != 1
    """)
    cloud_only_count, cloud_only_bytes = cur.fetchone()

    # Query local originals currently sitting in Recently Deleted (still occupying Mac SSD!)
    cur.execute("""
        SELECT COUNT(*), COALESCE(SUM(r.ZDATALENGTH), 0)
        FROM ZINTERNALRESOURCE r
        JOIN ZASSET a ON r.ZASSET = a.Z_PK
        WHERE a.ZTRASHEDSTATE = 1 AND r.ZDATASTORESUBTYPE = 1 AND r.ZLOCALAVAILABILITY = 1
    """)
    recently_deleted_count, recently_deleted_bytes = cur.fetchone()
    con.close()

    local_assets: List[LocalAsset] = []
    local_bytes = 0
    for uuid, cloud_guid, zdir, zfn, orig_fn, dt, kind in assets_rows:
        if not uuid or not zdir or not zfn:
            continue
        rel = os.path.join(zdir, zfn)
        src = os.path.join(orig_dir, rel)
        if os.path.isfile(src):
            try:
                sz = os.path.getsize(src)
            except OSError:
                continue
            local_assets.append(
                LocalAsset(
                    asset_uuid=uuid,
                    cloud_guid=cloud_guid,
                    rel_orig_path=rel,
                    src_path=src,
                    original_filename=orig_fn or zfn,
                    date_created_apple=dt,
                    media_kind=int(kind or 0),
                    file_size=sz,
                )
            )
            local_bytes += sz

    stats = {
        "total_active": len(assets_rows),
        "local_count": len(local_assets),
        "local_bytes": local_bytes,
        "cloud_only_count": int(cloud_only_count or 0),
        "cloud_only_bytes": int(cloud_only_bytes or 0),
        "recently_deleted_count": int(recently_deleted_count or 0),
        "recently_deleted_bytes": int(recently_deleted_bytes or 0),
    }
    return local_assets, stats


def compute_target_rel_dir_and_name(asset: LocalAsset) -> Tuple[str, str, str, float]:
    if asset.date_created_apple is not None:
        dt_obj = (APPLE_EPOCH + datetime.timedelta(seconds=asset.date_created_apple)).astimezone(LOCAL_TZ)
        rel_dir = os.path.join(dt_obj.strftime("%Y"), dt_obj.strftime("%Y-%m"))
        mtime = dt_obj.timestamp()
    else:
        rel_dir = "Unknown Date"
        mtime = os.path.getmtime(asset.src_path)

    clean_name = sanitize_filename(asset.original_filename)
    base, ext = os.path.splitext(clean_name)
    if not ext:
        _, src_ext = os.path.splitext(asset.src_path)
        ext = src_ext
    return rel_dir, base, ext, mtime


def resolve_non_conflicting_rel_path(
    backup_root: str,
    rel_dir: str,
    base: str,
    ext: str,
    asset_uuid: str,
    reserved_lower: Set[str],
) -> str:
    """
    Pick a unique, case-insensitive-safe destination relative path on ExFAT
    without ever colliding with an existing file or reserved path.
    """
    candidate = os.path.join(rel_dir, f"{base}{ext}")
    if candidate.lower() not in reserved_lower and not os.path.exists(os.path.join(backup_root, candidate)):
        reserved_lower.add(candidate.lower())
        return candidate

    short_id = asset_uuid.replace("-", "")[:8].lower()
    candidate = os.path.join(rel_dir, f"{base}_{short_id}{ext}")
    if candidate.lower() not in reserved_lower and not os.path.exists(os.path.join(backup_root, candidate)):
        reserved_lower.add(candidate.lower())
        return candidate

    counter = 1
    while True:
        candidate = os.path.join(rel_dir, f"{base}_{short_id}_{counter}{ext}")
        if candidate.lower() not in reserved_lower and not os.path.exists(os.path.join(backup_root, candidate)):
            reserved_lower.add(candidate.lower())
            return candidate
        counter += 1


def load_manifest_maps(manifest_path: str) -> Tuple[Dict[str, Tuple], Dict[str, Tuple], Set[str]]:
    con = init_manifest_db(manifest_path)
    rows = con.execute(
        "SELECT asset_uuid, sha256, file_size, rel_dest_path, cleared_from_photos FROM archived_assets"
    ).fetchall()
    con.close()
    by_uuid = {r[0]: r for r in rows}
    by_sha: Dict[str, Tuple] = {}
    used_dests_lower: Set[str] = set()
    for r in rows:
        by_sha.setdefault(r[1], r)
        used_dests_lower.add(r[3].lower())
    return by_uuid, by_sha, used_dests_lower


def append_audit_log(log_dir: str, event: str, payload: dict) -> None:
    os.makedirs(log_dir, exist_ok=True)
    log_path = os.path.join(log_dir, "audit.jsonl")
    record = {"ts": now_iso(), "event": event, **payload}
    with open(log_path, "a", encoding="utf-8") as f:
        f.write(json.dumps(record) + "\n")


def emit(obj: dict, json_stream: bool) -> None:
    if json_stream:
        print(json.dumps(obj), flush=True)
    else:
        msg = obj.get("message") or json.dumps(obj)
        print(msg, flush=True)


def cmd_status(args: argparse.Namespace) -> int:
    ssd_mounted = is_ssd_mounted(args.ssd_volume)
    backup_root = os.path.join(args.ssd_volume, args.backup_subdir)
    manifest_path = sync_manifests(args.ssd_volume, args.backup_subdir, args.state_dir)
    by_uuid, _, _ = load_manifest_maps(manifest_path)

    mac_total, mac_used, mac_avail = get_disk_usage(os.path.expanduser("~"))
    if ssd_mounted:
        ssd_total, ssd_used, ssd_avail = get_disk_usage(args.ssd_volume)
    else:
        ssd_total = ssd_used = ssd_avail = 0

    local_assets, stats = read_photos_library(args.photos_lib)

    ready_to_transfer = []
    ready_to_clear = []
    for asset in local_assets:
        rec = by_uuid.get(asset.asset_uuid)
        if rec is None:
            ready_to_transfer.append(asset)
        else:
            # If SSD is mounted, verify target file still exists on SSD with matching size
            if ssd_mounted:
                dest_full = os.path.join(backup_root, rec[3])
                if os.path.isfile(dest_full) and os.path.getsize(dest_full) == rec[2]:
                    ready_to_clear.append(asset)
                else:
                    # Missing on SSD -> needs re-transfer!
                    ready_to_transfer.append(asset)
            else:
                ready_to_clear.append(asset)

    # Read lastSyncDate from syncstatus.plist if available
    last_sync = None
    sync_plist = os.path.join(
        args.photos_lib, "resources/cpl/cloudsync.noindex/syncstatus.plist"
    )
    if os.path.exists(sync_plist):
        try:
            import plistlib

            with open(sync_plist, "rb") as f:
                pl = plistlib.load(f)
            lsd = pl.get("lastSyncDate")
            if lsd:
                if lsd.tzinfo is None:
                    lsd = lsd.replace(tzinfo=datetime.timezone.utc)
                last_sync = lsd.astimezone(LOCAL_TZ).strftime("%Y-%m-%d %H:%M:%S")
        except Exception:
            pass

    archived_count = len(by_uuid)
    archived_bytes = sum(r[2] for r in by_uuid.values())

    status = {
        "timestamp": now_iso(),
        "ssd_mounted": ssd_mounted,
        "ssd_volume": args.ssd_volume,
        "backup_root": backup_root,
        "ssd_total_gb": round(ssd_total / 1073741824.0, 2),
        "ssd_free_gb": round(ssd_avail / 1073741824.0, 2),
        "mac_total_gb": round(mac_total / 1073741824.0, 2),
        "mac_free_gb": round(mac_avail / 1073741824.0, 2),
        "mac_used_pct": round((mac_used / mac_total) * 100.0, 1) if mac_total else 0.0,
        "power_source": get_power_source(),
        "last_icloud_sync": last_sync,
        "photos_total_active": stats["total_active"],
        "photos_local_count": stats["local_count"],
        "photos_local_gb": round(stats["local_bytes"] / 1073741824.0, 2),
        "photos_cloud_only_count": stats["cloud_only_count"],
        "photos_cloud_only_gb": round(stats["cloud_only_bytes"] / 1073741824.0, 2),
        "archived_count": archived_count,
        "archived_gb": round(archived_bytes / 1073741824.0, 2),
        "ready_to_transfer_count": len(ready_to_transfer),
        "ready_to_transfer_gb": round(sum(a.file_size for a in ready_to_transfer) / 1073741824.0, 2),
        "ready_to_clear_count": len(ready_to_clear),
        "ready_to_clear_gb": round(sum(a.file_size for a in ready_to_clear) / 1073741824.0, 2),
        "recently_deleted_count": stats["recently_deleted_count"],
        "recently_deleted_gb": round(stats["recently_deleted_bytes"] / 1073741824.0, 2),
    }

    if args.json:
        print(json.dumps(status, indent=2))
    else:
        ssd_state = f"CONNECTED ({status['ssd_free_gb']} GB free)" if ssd_mounted else "NOT CONNECTED"
        print(f"External SSD:        {ssd_state}")
        print(f"Mac Disk Free:      {status['mac_free_gb']} GB / {status['mac_total_gb']} GB ({status['mac_used_pct']}% used)")
        print(f"Power Source:       {status['power_source']}")
        print(f"Last iCloud Sync:   {status['last_icloud_sync'] or 'Unknown'}")
        print(f"Active Photos:      {status['photos_total_active']} total | {status['photos_local_count']} local ({status['photos_local_gb']} GB) | {status['photos_cloud_only_count']} cloud-only ({status['photos_cloud_only_gb']} GB)")
        print(f"Verified on SSD:    {status['archived_count']} ({status['archived_gb']} GB)")
        print(f"Ready to Transfer:  {status['ready_to_transfer_count']} ({status['ready_to_transfer_gb']} GB)")
        print(f"Ready to Clear:     {status['ready_to_clear_count']} ({status['ready_to_clear_gb']} GB)")
    return 0


def cmd_index_existing(args: argparse.Namespace) -> int:
    """
    Index already-copied files in `/Volumes/ExternalSSD/iCloud Photos Backup` by matching them
    against local Photos originals, verifying byte-for-byte SHA-256 checksums, and populating
    the manifest so zero existing files are ever duplicated.
    """
    if not is_ssd_mounted(args.ssd_volume):
        print(f"ERROR: SSD volume not mounted: {args.ssd_volume}", file=sys.stderr)
        return 1

    backup_root = os.path.join(args.ssd_volume, args.backup_subdir)
    if not os.path.isdir(backup_root):
        print(f"ERROR: Backup folder does not exist: {backup_root}", file=sys.stderr)
        return 1

    manifest_path = sync_manifests(args.ssd_volume, args.backup_subdir, args.state_dir)
    by_uuid, _, _ = load_manifest_maps(manifest_path)

    # 1. Scan all files on SSD by (rel_dir_lower, size) for fast exact lookup
    ssd_index: Dict[Tuple[str, int], List[str]] = {}
    ssd_total_files = 0
    for root, _, files in os.walk(backup_root):
        for fn in files:
            if fn.startswith("."):
                continue
            full = os.path.join(root, fn)
            rel = os.path.relpath(full, backup_root)
            rel_dir = os.path.dirname(rel).lower()
            sz = os.path.getsize(full)
            ssd_index.setdefault((rel_dir, sz), []).append(rel)
            ssd_total_files += 1

    local_assets, _ = read_photos_library(args.photos_lib)
    print(f"Indexing {ssd_total_files} files on SSD against {len(local_assets)} local originals...", flush=True)

    con = init_manifest_db(manifest_path)
    ts = now_iso()
    indexed = 0
    already_in_manifest = 0
    unmatched = 0
    hash_mismatches = 0
    claimed_ssd_paths: Set[str] = set()
    t0 = time.time()
    bytes_hashed = 0

    for idx, asset in enumerate(local_assets, 1):
        if asset.asset_uuid in by_uuid:
            already_in_manifest += 1
            claimed_ssd_paths.add(by_uuid[asset.asset_uuid][3].lower())
            continue

        rel_dir, base, ext, mtime = compute_target_rel_dir_and_name(asset)
        candidates = ssd_index.get((rel_dir.lower(), asset.file_size), [])
        # Prefer exact filename match first
        preferred_name = f"{base}{ext}".lower()
        candidates_sorted = sorted(
            candidates,
            key=lambda rel: (0 if os.path.basename(rel).lower() == preferred_name else 1, rel),
        )

        matched_rel = None
        matched_sha = None
        src_sha = None

        for rel in candidates_sorted:
            if rel.lower() in claimed_ssd_paths:
                continue
            ssd_full = os.path.join(backup_root, rel)
            if args.verify_hash:
                if src_sha is None:
                    src_sha = sha256_file(asset.src_path)
                    bytes_hashed += asset.file_size
                dst_sha = sha256_file(ssd_full)
                bytes_hashed += asset.file_size
                if src_sha == dst_sha:
                    matched_rel = rel
                    matched_sha = dst_sha
                    break
                else:
                    if os.path.basename(rel).lower() == preferred_name:
                        hash_mismatches += 1
            else:
                if src_sha is None:
                    src_sha = sha256_file(asset.src_path)
                    bytes_hashed += asset.file_size
                matched_rel = rel
                matched_sha = src_sha
                break

        if matched_rel and matched_sha:
            claimed_ssd_paths.add(matched_rel.lower())
            con.execute(
                """
                INSERT OR REPLACE INTO archived_assets
                (asset_uuid, cloud_guid, sha256, file_size, original_filename, rel_dest_path,
                 media_kind, date_created, archived_at, verified_at, cleared_from_photos)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                """,
                (
                    asset.asset_uuid,
                    asset.cloud_guid,
                    matched_sha,
                    asset.file_size,
                    asset.original_filename,
                    matched_rel,
                    asset.media_kind,
                    mtime,
                    ts,
                    ts,
                ),
            )
            indexed += 1
        else:
            unmatched += 1

        if idx % 500 == 0 or idx == len(local_assets):
            con.commit()
            elapsed = time.time() - t0
            mb_s = (bytes_hashed / 1048576.0) / max(elapsed, 0.1)
            print(
                f"Progress: {idx}/{len(local_assets)} ({idx*100/len(local_assets):.1f}%) | "
                f"Indexed & SHA-256 Verified: {indexed} | Already indexed: {already_in_manifest} | "
                f"Unmatched: {unmatched} | Hash Mismatches: {hash_mismatches} | "
                f"Read speed: {mb_s:.0f} MB/s ({elapsed:.0f}s)",
                flush=True,
            )

    con.execute(
        """
        INSERT INTO run_history (run_type, started_at, finished_at, items_processed, bytes_processed, errors, notes)
        VALUES ('index-existing', ?, ?, ?, ?, ?, ?)
        """,
        (ts, now_iso(), indexed, bytes_hashed, hash_mismatches, f"unmatched={unmatched}"),
    )
    con.commit()
    con.close()
    mirror_ssd_to_local(args.ssd_volume, args.backup_subdir, args.state_dir)
    append_audit_log(
        args.log_dir,
        "index-existing",
        {
            "indexed": indexed,
            "already_in_manifest": already_in_manifest,
            "unmatched": unmatched,
            "hash_mismatches": hash_mismatches,
        },
    )
    print(
        f"\nINDEX SUMMARY: indexed={indexed}, already_indexed={already_in_manifest}, "
        f"unmatched={unmatched}, hash_mismatches={hash_mismatches}",
        flush=True,
    )
    return 0 if hash_mismatches == 0 else 2


def cmd_transfer(args: argparse.Namespace) -> int:
    """
    Incremental, zero-duplicate, zero-conflict transfer of NEW locally downloaded originals to SSD.
    Uses atomic .part copy + SHA-256 read-back verification + ExFAT dot_clean.
    """
    js = args.json_stream
    if not is_ssd_mounted(args.ssd_volume):
        emit({"type": "error", "message": f"External SSD not connected at {args.ssd_volume}"}, js)
        return 1

    backup_root = os.path.join(args.ssd_volume, args.backup_subdir)
    os.makedirs(backup_root, exist_ok=True)
    manifest_path = sync_manifests(args.ssd_volume, args.backup_subdir, args.state_dir)
    by_uuid, by_sha, used_dests_lower = load_manifest_maps(manifest_path)

    # Clean up any leftover .part files from a previously interrupted run
    for root, _, files in os.walk(backup_root):
        for fn in files:
            if ".part." in fn:
                try:
                    os.remove(os.path.join(root, fn))
                except OSError:
                    pass

    local_assets, _ = read_photos_library(args.photos_lib)

    # Filter out assets already verified on SSD by UUID
    candidates: List[LocalAsset] = []
    skipped_uuid = 0
    for asset in local_assets:
        rec = by_uuid.get(asset.asset_uuid)
        if rec is not None:
            dest_full = os.path.join(backup_root, rec[3])
            if os.path.isfile(dest_full) and os.path.getsize(dest_full) == rec[2]:
                skipped_uuid += 1
                continue
        candidates.append(asset)

    needed_bytes = sum(a.file_size for a in candidates)
    _, _, ssd_avail = get_disk_usage(args.ssd_volume)
    if not args.dry_run and needed_bytes + MIN_SSD_HEADROOM_BYTES > ssd_avail:
        emit(
            {
                "type": "error",
                "message": (
                    f"Not enough space on SSD: need {(needed_bytes + MIN_SSD_HEADROOM_BYTES)/1073741824:.2f} GB "
                    f"(incl. headroom), only {ssd_avail/1073741824:.2f} GB free."
                ),
            },
            js,
        )
        return 1

    emit(
        {
            "type": "start",
            "total_candidates": len(candidates),
            "total_bytes": needed_bytes,
            "skipped_uuid": skipped_uuid,
            "dry_run": args.dry_run,
            "message": (
                f"Transfer check: {len(candidates)} new local items ({needed_bytes/1073741824:.2f} GB) to process; "
                f"{skipped_uuid} already archived on SSD."
            ),
        },
        js,
    )

    if len(candidates) == 0:
        emit(
            {
                "type": "done",
                "copied": 0,
                "copied_bytes": 0,
                "duplicates_skipped": skipped_uuid,
                "errors": 0,
                "message": "Everything downloaded locally is already safely backed up on External SSD (0 duplicates).",
            },
            js,
        )
        return 0

    con = init_manifest_db(manifest_path)
    started_at = now_iso()
    copied = 0
    copied_bytes = 0
    skipped_sha_dup = 0
    errors: List[str] = []
    touched_dirs: Set[str] = set()
    t0 = time.time()

    for idx, asset in enumerate(candidates, 1):
        try:
            src_sha = sha256_file(asset.src_path)
            rel_dir, base, ext, mtime = compute_target_rel_dir_and_name(asset)

            # Layer 2 deduplication: content SHA-256 already archived on SSD!
            existing_sha = by_sha.get(src_sha)
            if existing_sha is not None:
                existing_dest = os.path.join(backup_root, existing_sha[3])
                if os.path.isfile(existing_dest) and os.path.getsize(existing_dest) == existing_sha[2]:
                    skipped_sha_dup += 1
                    if not args.dry_run:
                        ts = now_iso()
                        con.execute(
                            """
                            INSERT OR REPLACE INTO archived_assets
                            (asset_uuid, cloud_guid, sha256, file_size, original_filename, rel_dest_path,
                             media_kind, date_created, archived_at, verified_at, cleared_from_photos)
                            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                            """,
                            (
                                asset.asset_uuid,
                                asset.cloud_guid,
                                src_sha,
                                asset.file_size,
                                asset.original_filename,
                                existing_sha[3],
                                asset.media_kind,
                                mtime,
                                ts,
                                ts,
                            ),
                        )
                        by_uuid[asset.asset_uuid] = (asset.asset_uuid, src_sha, asset.file_size, existing_sha[3], 0)
                    continue

            # Layer 3: conflict-safe non-overwriting destination path
            rel_dest = resolve_non_conflicting_rel_path(
                backup_root, rel_dir, base, ext, asset.asset_uuid, used_dests_lower
            )
            dest_full = os.path.join(backup_root, rel_dest)

            if args.dry_run:
                copied += 1
                copied_bytes += asset.file_size
                continue

            dest_parent = os.path.dirname(dest_full)
            os.makedirs(dest_parent, exist_ok=True)
            touched_dirs.add(dest_parent)

            # Atomic .part copy + read-back SHA-256 QA verification
            part_path = f"{dest_full}.part.{os.getpid()}"
            try:
                shutil.copyfile(asset.src_path, part_path)
                dst_size = os.path.getsize(part_path)
                dst_sha = sha256_file(part_path)
                if dst_size != asset.file_size or dst_sha != src_sha:
                    raise IOError(
                        f"QA checksum mismatch for {asset.original_filename}: "
                        f"src={src_sha[:12]}({asset.file_size}) dst={dst_sha[:12]}({dst_size})"
                    )
                os.replace(part_path, dest_full)
                try:
                    os.utime(dest_full, (mtime, mtime))
                except OSError:
                    pass
            except Exception:
                if os.path.exists(part_path):
                    try:
                        os.remove(part_path)
                    except OSError:
                        pass
                raise

            ts = now_iso()
            con.execute(
                """
                INSERT OR REPLACE INTO archived_assets
                (asset_uuid, cloud_guid, sha256, file_size, original_filename, rel_dest_path,
                 media_kind, date_created, archived_at, verified_at, cleared_from_photos)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                """,
                (
                    asset.asset_uuid,
                    asset.cloud_guid,
                    src_sha,
                    asset.file_size,
                    asset.original_filename,
                    rel_dest,
                    asset.media_kind,
                    mtime,
                    ts,
                    ts,
                ),
            )
            by_uuid[asset.asset_uuid] = (asset.asset_uuid, src_sha, asset.file_size, rel_dest, 0)
            by_sha[src_sha] = by_uuid[asset.asset_uuid]
            copied += 1
            copied_bytes += asset.file_size

            if copied % 25 == 0:
                con.commit()
        except Exception as e:
            errors.append(f"{asset.asset_uuid} ({asset.original_filename}): {e}")

        if idx % 10 == 0 or idx == len(candidates):
            elapsed = time.time() - t0
            mb_s = (copied_bytes / 1048576.0) / max(elapsed, 0.1)
            emit(
                {
                    "type": "progress",
                    "current": idx,
                    "total": len(candidates),
                    "pct": round(idx * 100.0 / len(candidates), 1),
                    "copied": copied,
                    "copied_bytes": copied_bytes,
                    "skipped_sha_dup": skipped_sha_dup,
                    "mb_per_sec": round(mb_s, 1),
                    "errors": len(errors),
                    "message": (
                        f"[{idx}/{len(candidates)} | {idx*100/len(candidates):.1f}%] "
                        f"Copied & SHA-256 verified: {copied} ({copied_bytes/1073741824:.2f} GB) | "
                        f"Content dups skipped: {skipped_sha_dup} | {mb_s:.1f} MB/s | Errors: {len(errors)}"
                    ),
                },
                js,
            )

    if not args.dry_run:
        con.execute(
            """
            INSERT INTO run_history (run_type, started_at, finished_at, items_processed, bytes_processed, duplicates_skipped, errors, notes)
            VALUES ('transfer', ?, ?, ?, ?, ?, ?, ?)
            """,
            (
                started_at,
                now_iso(),
                copied,
                copied_bytes,
                skipped_uuid + skipped_sha_dup,
                len(errors),
                "; ".join(errors[:5]) if errors else "ok",
            ),
        )
        con.commit()
    con.close()

    # Strip macOS ._ clutter on touched ExFAT folders
    if not args.dry_run and touched_dirs and shutil.which("dot_clean"):
        for d in sorted(touched_dirs):
            subprocess.run(["dot_clean", "-m", d], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    if not args.dry_run:
        mirror_ssd_to_local(args.ssd_volume, args.backup_subdir, args.state_dir)
        append_audit_log(
            args.log_dir,
            "transfer",
            {
                "copied": copied,
                "copied_bytes": copied_bytes,
                "skipped_uuid": skipped_uuid,
                "skipped_sha_dup": skipped_sha_dup,
                "errors": len(errors),
            },
        )

    emit(
        {
            "type": "done",
            "copied": copied,
            "copied_bytes": copied_bytes,
            "duplicates_skipped": skipped_uuid + skipped_sha_dup,
            "errors": len(errors),
            "error_samples": errors[:10],
            "dry_run": args.dry_run,
            "message": (
                f"Done{' (DRY RUN)' if args.dry_run else ''}: copied={copied} "
                f"({copied_bytes/1073741824:.2f} GB), duplicates_skipped={skipped_uuid + skipped_sha_dup}, "
                f"errors={len(errors)}"
            ),
        },
        js,
    )
    return 0 if not errors else 2


def cmd_list_clearable(args: argparse.Namespace) -> int:
    """
    Mandatory Pre-Clear QA Gate:
    Returns ONLY local Photos assets that are currently verified on the mounted SSD
    (file exists on SSD + exact size match + optional live SHA-256 re-verification).
    """
    if not is_ssd_mounted(args.ssd_volume):
        print(json.dumps({"ok": False, "error": "External SSD must be connected to verify files before clearing."}))
        return 1

    backup_root = os.path.join(args.ssd_volume, args.backup_subdir)
    manifest_path = sync_manifests(args.ssd_volume, args.backup_subdir, args.state_dir)
    by_uuid, _, _ = load_manifest_maps(manifest_path)
    local_assets, _ = read_photos_library(args.photos_lib)

    verified = []
    failed_qa = 0
    total_bytes = 0

    for asset in local_assets:
        rec = by_uuid.get(asset.asset_uuid)
        if rec is None:
            continue
        _, expected_sha, expected_size, rel_dest, _ = rec
        ssd_full = os.path.join(backup_root, rel_dest)
        if not os.path.isfile(ssd_full):
            failed_qa += 1
            continue
        if os.path.getsize(ssd_full) != expected_size or expected_size != asset.file_size:
            failed_qa += 1
            continue
        if args.verify_hash:
            if sha256_file(ssd_full) != expected_sha:
                failed_qa += 1
                continue
        verified.append(
            {
                "uuid": asset.asset_uuid,
                "local_identifier": f"{asset.asset_uuid}/L0/001",
                "file_size": asset.file_size,
                "rel_dest_path": rel_dest,
            }
        )
        total_bytes += asset.file_size

    out = {
        "ok": True,
        "count": len(verified),
        "total_bytes": total_bytes,
        "total_gb": round(total_bytes / 1073741824.0, 2),
        "failed_qa_skipped": failed_qa,
        "items": verified,
    }
    print(json.dumps(out))
    return 0


def cmd_mark_cleared(args: argparse.Namespace) -> int:
    with open(args.uuids_file, "r", encoding="utf-8") as f:
        uuids = [line.strip().split("/")[0] for line in f if line.strip()]
    if not uuids:
        return 0
    manifest_path = sync_manifests(args.ssd_volume, args.backup_subdir, args.state_dir)
    con = init_manifest_db(manifest_path)
    ts = now_iso()
    con.executemany(
        "UPDATE archived_assets SET cleared_from_photos=1, cleared_at=? WHERE asset_uuid=?",
        [(ts, u) for u in uuids],
    )
    con.commit()
    con.close()
    mirror_ssd_to_local(args.ssd_volume, args.backup_subdir, args.state_dir)
    append_audit_log(args.log_dir, "mark-cleared", {"count": len(uuids)})
    print(json.dumps({"ok": True, "marked_cleared": len(uuids)}))
    return 0


def cmd_verify(args: argparse.Namespace) -> int:
    """
    Full QA Archive Integrity Audit: verifies every manifest entry exists on SSD with matching size
    (and full SHA-256 hash when --deep is passed).
    """
    js = args.json_stream
    if not is_ssd_mounted(args.ssd_volume):
        emit({"type": "error", "message": f"External SSD not connected at {args.ssd_volume}"}, js)
        return 1

    backup_root = os.path.join(args.ssd_volume, args.backup_subdir)
    manifest_path = sync_manifests(args.ssd_volume, args.backup_subdir, args.state_dir)
    con = init_manifest_db(manifest_path)
    rows = con.execute(
        "SELECT asset_uuid, sha256, file_size, rel_dest_path FROM archived_assets"
    ).fetchall()
    con.close()

    missing = []
    size_mismatch = []
    hash_mismatch = []
    ok_count = 0
    total_bytes = 0
    t0 = time.time()

    for idx, (uuid, expected_sha, expected_size, rel_dest) in enumerate(rows, 1):
        full = os.path.join(backup_root, rel_dest)
        if not os.path.isfile(full):
            missing.append(rel_dest)
        else:
            actual_size = os.path.getsize(full)
            if actual_size != expected_size:
                size_mismatch.append(f"{rel_dest} (expected {expected_size}, got {actual_size})")
            elif args.deep:
                actual_sha = sha256_file(full)
                if actual_sha != expected_sha:
                    hash_mismatch.append(rel_dest)
                else:
                    ok_count += 1
                    total_bytes += actual_size
            else:
                ok_count += 1
                total_bytes += actual_size

        if args.deep and (idx % 200 == 0 or idx == len(rows)):
            emit(
                {
                    "type": "progress",
                    "current": idx,
                    "total": len(rows),
                    "pct": round(idx * 100.0 / max(len(rows), 1), 1),
                    "message": f"Deep QA Verify: {idx}/{len(rows)} ({idx*100/max(len(rows),1):.1f}%)",
                },
                js,
            )

    # Check for leftover .part or ._ clutter
    part_files = 0
    dot_files = 0
    for _, _, files in os.walk(backup_root):
        for fn in files:
            if ".part." in fn:
                part_files += 1
            elif fn.startswith("._"):
                dot_files += 1

    passed = (len(missing) == 0 and len(size_mismatch) == 0 and len(hash_mismatch) == 0)
    summary = {
        "type": "done",
        "passed": passed,
        "mode": "deep-sha256" if args.deep else "fast-size",
        "total_manifest": len(rows),
        "verified_ok": ok_count,
        "verified_gb": round(total_bytes / 1073741824.0, 2),
        "missing": len(missing),
        "size_mismatch": len(size_mismatch),
        "hash_mismatch": len(hash_mismatch),
        "stray_part_files": part_files,
        "stray_dot_files": dot_files,
        "elapsed_sec": round(time.time() - t0, 1),
        "message": (
            f"QA Audit {'PASSED' if passed else 'FAILED'} ({'SHA-256' if args.deep else 'Size'}): "
            f"{ok_count}/{len(rows)} files verified ({total_bytes/1073741824:.2f} GB), "
            f"missing={len(missing)}, size_err={len(size_mismatch)}, hash_err={len(hash_mismatch)}"
        ),
    }
    append_audit_log(args.log_dir, "verify", summary)
    emit(summary, js)
    return 0 if passed else 2


def cmd_list_missing_cloud(args: argparse.Namespace) -> int:
    """
    Return ONLY active cloud-only Photos assets whose UUID is NOT already verified on External SSD.
    Guarantees selective iCloud downloading NEVER re-downloads anything already on the external SSD.
    """
    if not is_ssd_mounted(args.ssd_volume):
        print(json.dumps({"ok": False, "error": "External SSD must be connected first."}))
        return 1

    backup_root = os.path.join(args.ssd_volume, args.backup_subdir)
    manifest_path = sync_manifests(args.ssd_volume, args.backup_subdir, args.state_dir)
    by_uuid, _, _ = load_manifest_maps(manifest_path)

    db_path = os.path.join(args.photos_lib, "database", "Photos.sqlite")
    orig_dir = os.path.join(args.photos_lib, "originals")
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=15.0)
    cur = con.cursor()
    cur.execute("""
        SELECT a.ZUUID, a.ZCLOUDASSETGUID, a.ZDIRECTORY, a.ZFILENAME,
               attr.ZORIGINALFILENAME, a.ZDATECREATED, a.ZKIND,
               COALESCE(r.ZDATALENGTH, 0)
        FROM ZASSET a
        LEFT JOIN ZADDITIONALASSETATTRIBUTES attr ON attr.ZASSET = a.Z_PK
        JOIN ZINTERNALRESOURCE r ON r.ZASSET = a.Z_PK AND r.ZDATASTORESUBTYPE = 1
        WHERE a.ZTRASHEDSTATE = 0
        ORDER BY a.ZDATECREATED ASC
    """)
    rows = cur.fetchall()
    con.close()

    missing = []
    skipped_already_on_ssd = 0
    skipped_already_local = 0
    total_bytes = 0

    for uuid, cloud_guid, zdir, zfn, orig_fn, dt, kind, data_len in rows:
        if not uuid:
            continue
        # 1. Skip anything ALREADY verified on external SSD!
        rec = by_uuid.get(uuid)
        if rec is not None:
            dest_full = os.path.join(backup_root, rec[3])
            if os.path.isfile(dest_full) and os.path.getsize(dest_full) == rec[2]:
                skipped_already_on_ssd += 1
                continue
        # 2. Skip anything already downloaded locally on Mac (handled by fast local transfer)
        if zdir and zfn and os.path.isfile(os.path.join(orig_dir, zdir, zfn)):
            skipped_already_local += 1
            continue

        if dt is not None:
            dt_obj = (APPLE_EPOCH + datetime.timedelta(seconds=dt)).astimezone(LOCAL_TZ)
            rel_dir = os.path.join(dt_obj.strftime("%Y"), dt_obj.strftime("%Y-%m"))
            mtime = dt_obj.timestamp()
        else:
            rel_dir = "Unknown Date"
            mtime = time.time()

        fn_raw = orig_fn or zfn or f"{uuid}.bin"
        clean_name = sanitize_filename(fn_raw)
        base, ext = os.path.splitext(clean_name)
        if not ext and zfn:
            _, ext = os.path.splitext(zfn)

        missing.append(
            {
                "uuid": uuid,
                "cloud_guid": cloud_guid or uuid,
                "local_identifier": f"{uuid}/L0/001",
                "original_filename": fn_raw,
                "rel_dir": rel_dir,
                "base": base,
                "ext": ext,
                "media_kind": int(kind or 0),
                "date_created_unix": mtime,
                "estimated_size": int(data_len or 0),
            }
        )
        total_bytes += int(data_len or 0)

    print(
        json.dumps(
            {
                "ok": True,
                "count": len(missing),
                "total_bytes": total_bytes,
                "total_gb": round(total_bytes / 1073741824.0, 2),
                "skipped_already_on_ssd": skipped_already_on_ssd,
                "skipped_already_local": skipped_already_local,
                "items": missing,
            }
        )
    )
    return 0


def cmd_ingest_staged(args: argparse.Namespace) -> int:
    """
    Finalize a single selectively-downloaded .part file on External SSD:
    - Computes SHA-256
    - Deduplicates against existing SSD manifest (deletes .part if exact SHA-256 already archived)
    - Resolves conflict-safe filename on ExFAT
    - Atomically renames .part -> final YYYY/YYYY-MM/<orig_filename> and updates dual manifest
    """
    if not is_ssd_mounted(args.ssd_volume):
        print(json.dumps({"ok": False, "error": "SSD not mounted"}))
        return 1
    if not os.path.isfile(args.part_path):
        print(json.dumps({"ok": False, "error": f"Staged file missing: {args.part_path}"}))
        return 1

    backup_root = os.path.join(args.ssd_volume, args.backup_subdir)
    manifest_path = sync_manifests(args.ssd_volume, args.backup_subdir, args.state_dir)
    by_uuid, by_sha, used_dests_lower = load_manifest_maps(manifest_path)

    file_size = os.path.getsize(args.part_path)
    if file_size == 0:
        os.remove(args.part_path)
        print(json.dumps({"ok": False, "error": "Downloaded file was 0 bytes"}))
        return 1

    file_sha = sha256_file(args.part_path)
    ts = now_iso()
    con = init_manifest_db(manifest_path)

    # Layer 2 content dedup: if exact SHA-256 is already on SSD, remove temp .part and link UUID!
    existing_sha = by_sha.get(file_sha)
    if existing_sha is not None:
        existing_dest = os.path.join(backup_root, existing_sha[3])
        if os.path.isfile(existing_dest) and os.path.getsize(existing_dest) == existing_sha[2]:
            try:
                os.remove(args.part_path)
            except OSError:
                pass
            con.execute(
                """
                INSERT OR REPLACE INTO archived_assets
                (asset_uuid, cloud_guid, sha256, file_size, original_filename, rel_dest_path,
                 media_kind, date_created, archived_at, verified_at, cleared_from_photos)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
                """,
                (
                    args.uuid,
                    args.cloud_guid or args.uuid,
                    file_sha,
                    file_size,
                    args.orig_filename,
                    existing_sha[3],
                    args.media_kind,
                    args.date_created,
                    ts,
                    ts,
                ),
            )
            con.commit()
            con.close()
            mirror_ssd_to_local(args.ssd_volume, args.backup_subdir, args.state_dir)
            print(json.dumps({"ok": True, "duplicate": True, "rel_dest_path": existing_sha[3], "file_size": file_size}))
            return 0

    clean_name = sanitize_filename(args.orig_filename)
    base, ext = os.path.splitext(clean_name)
    if not ext:
        ext = args.fallback_ext or ".bin"
    rel_dest = resolve_non_conflicting_rel_path(
        backup_root, args.rel_dir, base, ext, args.uuid, used_dests_lower
    )
    dest_full = os.path.join(backup_root, rel_dest)
    os.makedirs(os.path.dirname(dest_full), exist_ok=True)
    os.replace(args.part_path, dest_full)
    try:
        os.utime(dest_full, (args.date_created, args.date_created))
    except OSError:
        pass

    con.execute(
        """
        INSERT OR REPLACE INTO archived_assets
        (asset_uuid, cloud_guid, sha256, file_size, original_filename, rel_dest_path,
         media_kind, date_created, archived_at, verified_at, cleared_from_photos)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0)
        """,
        (
            args.uuid,
            args.cloud_guid or args.uuid,
            file_sha,
            file_size,
            args.orig_filename,
            rel_dest,
            args.media_kind,
            args.date_created,
            ts,
            ts,
        ),
    )
    con.commit()
    con.close()
    mirror_ssd_to_local(args.ssd_volume, args.backup_subdir, args.state_dir)
    print(json.dumps({"ok": True, "duplicate": False, "rel_dest_path": rel_dest, "file_size": file_size, "sha256": file_sha}))
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="PhotoOffload Engine")
    p.add_argument("--photos-lib", default=DEFAULT_PHOTOS_LIB)
    p.add_argument("--ssd-volume", default=DEFAULT_SSD_VOLUME)
    p.add_argument("--backup-subdir", default=DEFAULT_BACKUP_SUBDIR)
    p.add_argument("--state-dir", default=DEFAULT_STATE_DIR)
    p.add_argument("--log-dir", default=DEFAULT_LOG_DIR)

    sub = p.add_subparsers(dest="cmd", required=True)

    p_st = sub.add_parser("status")
    p_st.add_argument("--json", action="store_true")

    p_idx = sub.add_parser("index-existing")
    p_idx.add_argument("--verify-hash", action="store_true", default=True)
    p_idx.add_argument("--no-verify-hash", dest="verify_hash", action="store_false")

    p_tr = sub.add_parser("transfer")
    p_tr.add_argument("--dry-run", action="store_true")
    p_tr.add_argument("--json-stream", action="store_true")

    p_cl = sub.add_parser("list-clearable")
    p_cl.add_argument("--verify-hash", action="store_true")

    p_mc = sub.add_parser("mark-cleared")
    p_mc.add_argument("--uuids-file", required=True)

    p_vf = sub.add_parser("verify")
    p_vf.add_argument("--deep", action="store_true")
    p_vf.add_argument("--json-stream", action="store_true")

    sub.add_parser("list-missing-cloud")

    p_ing = sub.add_parser("ingest-staged")
    p_ing.add_argument("--uuid", required=True)
    p_ing.add_argument("--cloud-guid", default="")
    p_ing.add_argument("--part-path", required=True)
    p_ing.add_argument("--orig-filename", required=True)
    p_ing.add_argument("--rel-dir", required=True)
    p_ing.add_argument("--fallback-ext", default="")
    p_ing.add_argument("--media-kind", type=int, default=0)
    p_ing.add_argument("--date-created", type=float, default=0.0)

    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    dispatch = {
        "status": cmd_status,
        "index-existing": cmd_index_existing,
        "transfer": cmd_transfer,
        "list-clearable": cmd_list_clearable,
        "mark-cleared": cmd_mark_cleared,
        "verify": cmd_verify,
        "list-missing-cloud": cmd_list_missing_cloud,
        "ingest-staged": cmd_ingest_staged,
    }
    return dispatch[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
