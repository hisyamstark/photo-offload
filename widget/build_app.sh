#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
APP_DIR="${PHOTOOFFLOAD_APP_DIR:-$HOME/Applications/PhotoOffloadWidget.app}"
MACOS_DIR="$APP_DIR/Contents/MacOS"
RES_DIR="$APP_DIR/Contents/Resources"

mkdir -p "$MACOS_DIR" "$RES_DIR"

echo "Compiling PhotoOffloadWidget.swift..."
mkdir -p /tmp/swift_modcache
TMPDIR=/tmp swiftc -O -swift-version 5 \
  -module-cache-path /tmp/swift_modcache \
  -framework Cocoa \
  -framework SwiftUI \
  -framework Photos \
  "$SCRIPT_DIR/PhotoOffloadWidget.swift" \
  -o "$MACOS_DIR/PhotoOffloadWidget"

cat > "$APP_DIR/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>PhotoOffloadWidget</string>
    <key>CFBundleIdentifier</key>
    <string>com.photooffload.widget</string>
    <key>CFBundleName</key>
    <string>PhotoOffload Assistant</string>
    <key>CFBundleDisplayName</key>
    <string>PhotoOffload Assistant</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleVersion</key>
    <string>1.0.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSPhotoLibraryUsageDescription</key>
    <string>PhotoOffload uses Photos access to download missing iCloud originals and safely move SSD-verified photos into Recently Deleted.</string>
    <key>NSRemovableVolumesUsageDescription</key>
    <string>PhotoOffload detects your external SSD and writes SHA-256 verified photo backups to it.</string>
</dict>
</plist>
EOF

echo "Ad-hoc signing app bundle..."
codesign --force --deep --sign - "$APP_DIR"

echo "Built successfully: $APP_DIR"
