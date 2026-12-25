# PhotoOffload Assistant

A native macOS Menu Bar + Desktop Widget app and SHA-256 verified archive engine that automates offloading **iPhone → iCloud Photos → Mac → External SSD** as **plain, unencrypted, directly viewable files** (`YYYY/YYYY-MM/<original_filename>`), with zero duplicates, zero conflicts, and a strict Pre-Clear safety gate.

## Features

- **Guided 4-Step Process Journey (`1. Check → 2. Decide → 3. Run → 4. Done`):**
  1. **Check Photos & Disks:** Scans Mac Photos, iCloud queue, and External SSD without modifying anything.
  2. **Review & Decide:** Shows exact counts/GB and lets you choose whether to download missing iCloud items and/or free internal Mac space after SSD verification.
  3. **Run & Verify:** Live progress bar, per-file download percentage, elapsed timer, and timestamped activity log.
  4. **Done:** Clear completion summary + shortcut to Photos → Recently Deleted.
- **Zero Duplicates & Zero Overwrites (3-Layer Deduplication):**
  - **Layer 1:** Apple Photos Asset UUID (`ZUUID`) tracked in a dual-stored SQLite manifest (stored on the External SSD and mirrored locally).
  - **Layer 2:** Byte-level **SHA-256 content hash** deduplication (skips identical media even if re-imported under another UUID).
  - **Layer 3:** Case-insensitive ExFAT filename conflict resolution (`_<short-uuid>` suffix) so distinct files never overwrite each other.
- **Atomic Verified Transfers:** Copies to a `.part` temp file, verifies byte-for-byte **SHA-256** read-back match on the SSD, atomically renames to `YYYY/YYYY-MM/<original_filename>`, preserves capture timestamps, and strips macOS `._*` AppleDouble clutter (`dot_clean -m`).
- **Selective Missing-Only iCloud Download:** Uses Apple's official **PhotoKit (`PHAssetResourceManager`)** to download only items not yet verified on the External SSD, with Pause/Resume and a 5 GB Mac free-space safety guard.
- **Safe Space Clearing (Never Corrupts Photos Library):** Hard-blocks clearing unless the External SSD is mounted and every file is verified intact on disk, then uses Apple's official **PhotoKit (`PHAssetChangeRequest.deleteAssets`)** to move verified items to Photos → **Recently Deleted** (30-day safety net).

## Requirements

- macOS 13+ (Apple Silicon or Intel) with Xcode Command Line Tools (`swiftc`)
- Python 3.9+
- An External SSD (works with ExFAT, APFS, or HFS+ — no formatting required)

## Installation

```bash
PHOTOOFFLOAD_SSD_VOLUME="/Volumes/YOUR_SSD_NAME" ./install.sh
```

Or build the widget app only:

```bash
./widget/build_app.sh
```

## Configuration (Environment Variables)

| Variable | Default | Description |
| :--- | :--- | :--- |
| `PHOTOOFFLOAD_SSD_VOLUME` | `/Volumes/ExternalSSD` | Mount path of your external drive |
| `PHOTOOFFLOAD_BACKUP_SUBDIR` | `iCloud Photos Backup` | Folder created inside the external drive |
| `PHOTOOFFLOAD_PHOTOS_LIB` | `~/Pictures/Photos Library.photoslibrary` | Path to Apple Photos library |
| `PHOTOOFFLOAD_STATE_DIR` | `~/PhotoOffload/state` | Local mirror directory for manifest SQLite |
| `PHOTOOFFLOAD_LOG_DIR` | `~/PhotoOffload/logs` | Audit log directory |

## CLI Usage & Automated QA Tests

```bash
# Run isolated automated QA test suite
python3 test_photo_offload_engine.py

# Check live status
PHOTOOFFLOAD_SSD_VOLUME="/Volumes/YOUR_SSD_NAME" python3 photo_offload_engine.py status

# Incremental zero-duplicate transfer
PHOTOOFFLOAD_SSD_VOLUME="/Volumes/YOUR_SSD_NAME" python3 photo_offload_engine.py transfer

# Deep SHA-256 archive integrity audit
PHOTOOFFLOAD_SSD_VOLUME="/Volumes/YOUR_SSD_NAME" python3 photo_offload_engine.py verify --deep
```

## License

MIT
