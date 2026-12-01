#!/usr/bin/env bash
set -euo pipefail

LABEL="io.github.ddangjin.dooray-board"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
APP_BIN="/Applications/DoorayBoard.app/Contents/MacOS/DoorayBoard"
LOG_PATH="$HOME/Library/Logs/dooray-board.log"
UID_NUM="$(id -u)"

if [[ ! -x "$APP_BIN" ]]; then
    echo "Error: $APP_BIN not found or not executable. Run build.sh first." >&2
    exit 1
fi

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>${LABEL}</string>
    <key>ProgramArguments</key>
    <array>
        <string>${APP_BIN}</string>
    </array>
    <key>RunAtLoad</key>
    <true/>
    <key>KeepAlive</key>
    <true/>
    <key>ThrottleInterval</key>
    <integer>5</integer>
    <key>ProcessType</key>
    <string>Interactive</string>
    <key>LimitLoadToSessionType</key>
    <string>Aqua</string>
    <key>StandardOutPath</key>
    <string>${LOG_PATH}</string>
    <key>StandardErrorPath</key>
    <string>${LOG_PATH}</string>
</dict>
</plist>
EOF

launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
pkill -x DoorayBoard 2>/dev/null || true
sleep 0.5
launchctl bootstrap "gui/${UID_NUM}" "$PLIST_PATH"
launchctl kickstart -k "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true

echo "Installed and started LaunchAgent: $PLIST_PATH"
