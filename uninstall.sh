#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run uninstall.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

source "$(dirname "$0")/launchagent-common.sh"
stop_dooray_board
rm -f "$PLIST_PATH"
rm -rf "$APP_DIR"

echo "Removed LaunchAgent plist and $APP_DIR."
echo ""
echo "Optional cleanup commands:"
echo "  defaults delete ${LABEL} 2>/dev/null || true"
echo "  rm -f \"$HOME/Library/Logs/dooray-board.log\""
