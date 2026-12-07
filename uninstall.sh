#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run uninstall.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

LABEL="io.github.ddangjin.dooray-board"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
APP_DIR="/Applications/DoorayBoard.app"
UID_NUM="$(id -u)"

echo "Stopping DoorayBoard LaunchAgent..."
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

rm -f "$PLIST_PATH" "/tmp/dooray-board-${UID_NUM}.lock"
rm -f "/tmp/dooray-board.lock" 2>/dev/null || true
rm -rf "$APP_DIR" /Applications/.DoorayBoard.app.new.* /Applications/.DoorayBoard.app.old.*

echo "Removed LaunchAgent plist, lock file, and $APP_DIR."
echo ""
echo "Optional cleanup commands:"
echo "  defaults delete ${LABEL} 2>/dev/null || true"
echo "  rm -f \"$HOME/Library/Logs/dooray-board.log\""
