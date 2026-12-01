#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run uninstall.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

LABEL="io.github.ddangjin.dooray-board"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
APP_DIR="/Applications/DoorayBoard.app"
LOCK_PATH="/tmp/dooray-board.lock"
UID_NUM="$(id -u)"

echo "Stopping DoorayBoard LaunchAgent..."
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
pkill -x DoorayBoard 2>/dev/null || true

rm -f "$PLIST_PATH" /tmp/dooray-board*.lock
rm -rf "$APP_DIR"

echo "Removed LaunchAgent plist, lock file, and $APP_DIR."
echo ""
echo "Optional cleanup commands:"
echo "  defaults delete ${LABEL} 2>/dev/null || true"
echo "  rm -f \"$HOME/Library/Logs/dooray-board.log\""
