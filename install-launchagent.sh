#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run install-launchagent.sh with sudo; LaunchAgents must run in your GUI user session." >&2
    exit 1
fi

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"
source ./launchagent-common.sh

if [[ ! -f "$APP_BIN" || ! -s "$APP_BIN" || ! -x "$APP_BIN" ]]; then
    echo "Error: $APP_BIN is missing, empty, or not executable. Run build.sh first." >&2
    exit 1
fi

read_service_registration
mkdir -p "$HOME/Library/Logs"

stage=$(mktemp -d "$PLIST_PATH.XXXXXX")
staged="$stage/$LABEL.plist"
backup="$stage/previous.plist"
previously_registered=0
publishing=0
restore_disabled=0
committed=0
interrupted=0

cleanup_install() {
    local result=$? rollback_failed=0
    trap - EXIT
    trap '' HUP INT TERM
    if (( ! committed )); then
        if (( publishing )); then
            # A signal can arrive after launchd registers the job but before bootstrap returns.
            if read_service_registration; then
                if (( registered )); then unregister_dooray_board || rollback_failed=1; fi
            else
                rollback_failed=1
            fi
            if [[ -e $backup ]]; then
                # Keep the backup until the old registration has also been restored.
                cp -p "$backup" "$staged" && mv -h "$staged" "$PLIST_PATH" || rollback_failed=1
            else
                rm -f "$PLIST_PATH" || rollback_failed=1
            fi
        fi
        if (( previously_registered && (publishing || interrupted) && ! rollback_failed )); then
            if read_service_registration; then
                if (( ! registered )); then
                    if confirm_dooray_board_stopped; then
                        launchctl bootstrap "$DOMAIN" "$PLIST_PATH" || rollback_failed=1
                    else
                        report_stop_failure 1
                        rollback_failed=1
                    fi
                fi
            else
                rollback_failed=1
            fi
        fi
        if (( restore_disabled )); then launchctl disable "$SERVICE" || rollback_failed=1; fi
    fi
    if (( rollback_failed )); then
        echo "Error: Could not restore the previous LaunchAgent state. Recovery files retained in $stage." >&2
        exit 1
    fi
    rm -rf "$stage" || echo "Warning: Could not remove LaunchAgent staging files at $stage." >&2
    exit "$result"
}

trap cleanup_install EXIT
trap 'interrupted=1; exit 129' HUP
trap 'interrupted=1; exit 130' INT
trap 'interrupted=1; exit 143' TERM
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
if [[ -f $PLIST_PATH ]]; then cp -p "$PLIST_PATH" "$backup"; fi
if (( registered )) && [[ ! -f $backup ]]; then
    echo "Error: Cannot replace $SERVICE without its previous plist." >&2
    exit 1
fi
previously_registered=$registered
disabled=$(launchctl print-disabled "$DOMAIN")
stop_dooray_board
publishing=1
mv -h "$staged" "$PLIST_PATH"
if grep -Eq '^[[:space:]]*"io\.github\.ddangjin\.dooray-board" => (disabled|true)[[:space:]]*$' <<< "$disabled"; then
    restore_disabled=1
    launchctl enable "$SERVICE"
fi
for attempt in 1 2 3; do
    if launchctl bootstrap "$DOMAIN" "$PLIST_PATH"; then
        committed=1
        echo "Installed and registered LaunchAgent: $PLIST_PATH"
        exit 0
    fi
    sleep 0.5
done
echo "Error: Could not register $SERVICE." >&2
exit 1
