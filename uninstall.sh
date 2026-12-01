#!/usr/bin/env bash
set -euo pipefail

LABEL="io.github.ddangjin.dooray-board"
PLIST_PATH="$HOME/Library/LaunchAgents/${LABEL}.plist"
APP_DIR="/Applications/DoorayBoard.app"
LOCK_PATH="/tmp/dooray-board.lock"
UID_NUM="$(id -u)"

echo "Stopping DoorayBoard LaunchAgent..."
launchctl bootout "gui/${UID_NUM}/${LABEL}" 2>/dev/null || true
pkill -x DoorayBoard 2>/dev/null || true

rm -f "$PLIST_PATH" "$LOCK_PATH"
rm -rf "$APP_DIR"

echo "Removed LaunchAgent plist, lock file, and $APP_DIR."
echo ""
echo "Optional cleanup commands:"
echo "  defaults delete ${LABEL} 2>/dev/null || true"
echo "  rm -f \"$HOME/Library/Logs/dooray-board.log\""
