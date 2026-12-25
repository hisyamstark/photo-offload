#!/bin/bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
INSTALL_DIR="$HOME/PhotoOffload"
PLIST_PATH="$HOME/Library/LaunchAgents/com.photooffload.widget.plist"
SSD_VOLUME="${PHOTOOFFLOAD_SSD_VOLUME:-/Volumes/ExternalSSD}"

mkdir -p "$INSTALL_DIR/widget" "$INSTALL_DIR/logs" "$INSTALL_DIR/state" "$HOME/Library/LaunchAgents"

cp "$REPO_DIR/photo_offload_engine.py" "$INSTALL_DIR/photo_offload_engine.py"
cp "$REPO_DIR/test_photo_offload_engine.py" "$INSTALL_DIR/test_photo_offload_engine.py"
cp "$REPO_DIR/widget/PhotoOffloadWidget.swift" "$INSTALL_DIR/widget/PhotoOffloadWidget.swift"
cp "$REPO_DIR/widget/build_app.sh" "$INSTALL_DIR/widget/build_app.sh"
chmod +x "$INSTALL_DIR/photo_offload_engine.py" "$INSTALL_DIR/test_photo_offload_engine.py" "$INSTALL_DIR/widget/build_app.sh"

"$INSTALL_DIR/widget/build_app.sh"

cat > "$PLIST_PATH" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.photooffload.widget</string>
    <key>ProgramArguments</key>
    <array>
        <string>$HOME/Applications/PhotoOffloadWidget.app/Contents/MacOS/PhotoOffloadWidget</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>PHOTOOFFLOAD_SSD_VOLUME</key>
        <string>$SSD_VOLUME</string>
    </dict>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <false/>
    <key>StandardOutPath</key>
    <string>$INSTALL_DIR/logs/widget.out.log</string>
    <key>StandardErrorPath</key>
    <string>$INSTALL_DIR/logs/widget.err.log</string>
</dict>
</plist>
EOF

UID_NUM="$(id -u)"
launchctl bootout "gui/$UID_NUM/com.photooffload.widget" 2>/dev/null || true
launchctl bootstrap "gui/$UID_NUM" "$PLIST_PATH"

echo "Installed and launched PhotoOffload Assistant!"
echo "External SSD target: $SSD_VOLUME"
