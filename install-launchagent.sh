#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run install-launchagent.sh with sudo; LaunchAgents must run in your GUI user session." >&2
    exit 1
fi

source "$(dirname "$0")/launchagent-common.sh"

if [[ ! -f "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    echo "Error: $APP_BIN not found or not executable. Run build.sh first." >&2
    exit 1
fi

mkdir -p "$HOME/Library/LaunchAgents" "$HOME/Library/Logs"

staged=$(mktemp "$PLIST_PATH.XXXXXX")
trap 'rm -f "$staged"' EXIT
cat > "$staged" <<EOF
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
</dict>
</plist>
EOF

plutil -lint "$staged" >/dev/null
stop_dooray_board
mv -h "$staged" "$PLIST_PATH"
launchctl enable "$SERVICE"
for attempt in 1 2 3; do
    if launchctl bootstrap "$DOMAIN" "$PLIST_PATH"; then
        echo "Installed and started LaunchAgent: $PLIST_PATH"
        exit 0
    fi
    sleep 0.5
done
echo "Error: Could not register $SERVICE." >&2
exit 1
