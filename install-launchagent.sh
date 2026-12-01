#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run install-launchagent.sh with sudo; LaunchAgents must run in your GUI user session." >&2
    exit 1
fi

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
pkill -u "$UID_NUM" -x DoorayBoard 2>/dev/null || true
for _ in {1..10}; do
    pgrep -u "$UID_NUM" -x DoorayBoard >/dev/null || break
    sleep 0.2
done
if pgrep -u "$UID_NUM" -x DoorayBoard >/dev/null; then
    pkill -KILL -u "$UID_NUM" -x DoorayBoard 2>/dev/null || true
    for _ in {1..5}; do
        pgrep -u "$UID_NUM" -x DoorayBoard >/dev/null || break
        sleep 0.2
    done
fi

launchctl enable "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true

BOOTSTRAPPED=0
for attempt in 1 2 3; do
    if launchctl bootstrap "gui/${UID_NUM}" "$PLIST_PATH" 2>/dev/null; then
        BOOTSTRAPPED=1
        break
    fi
    sleep 0.5
done
if [[ "$BOOTSTRAPPED" -ne 1 ]]; then
    launchctl bootstrap "gui/${UID_NUM}" "$PLIST_PATH" 2>/dev/null \
        || launchctl kickstart -k "gui/${UID_NUM}/${LABEL}"
fi

echo "Installed and started LaunchAgent: $PLIST_PATH"
