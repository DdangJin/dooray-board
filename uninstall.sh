#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run uninstall.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"
source ./launchagent-common.sh
stop_dooray_board
rm -f "$PLIST_PATH"
rm -rf "$APP_DIR"

echo "Removed LaunchAgent plist and $APP_DIR."
echo "ServiceManagement login items were not changed. See docs/USAGE.md for removal steps."
echo ""
echo "Optional cleanup commands (only if no other copy needs these settings or logs):"
echo "  defaults delete ${LABEL} 2>/dev/null || true"
echo "  rm -f \"$HOME/Library/Logs/dooray-board.log\""
