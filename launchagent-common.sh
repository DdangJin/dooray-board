#!/usr/bin/env bash
LABEL=io.github.ddangjin.dooray-board
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
APP_DIR=/Applications/DoorayBoard.app
APP_BIN="$APP_DIR/Contents/MacOS/DoorayBoard"
UID_NUM=$(id -u)
DOMAIN="gui/$UID_NUM"
SERVICE="$DOMAIN/$LABEL"

if [[ -L $PLIST_PATH || ( -e $PLIST_PATH && ! -f $PLIST_PATH ) ]]; then
    echo "Error: Invalid LaunchAgent path: $PLIST_PATH" >&2
    exit 1
fi
if [[ -e $APP_DIR || -L $APP_DIR ]]; then
    if [[ -L $APP_DIR || -L $APP_DIR/Contents || -L $APP_DIR/Contents/Info.plist ||
          -L $APP_DIR/Contents/MacOS || -L $APP_BIN || ! -d $APP_DIR ]] ||
        [[ $(plutil -extract CFBundleIdentifier raw -o - "$APP_DIR/Contents/Info.plist" 2>/dev/null) != "$LABEL" ]]; then
        echo "Error: Refusing to modify a link or unrelated bundle at $APP_DIR." >&2
        exit 1
    fi
fi

service_registered() {
    local status=0
    launchctl print "$SERVICE" >/dev/null 2>&1 || status=$?
    if [[ $status == 0 ]]; then return 0; fi
    # launchd reports 113 for an unknown service. A missing GUI domain is not success.
    if [[ $status == 113 ]] && launchctl print "$DOMAIN" >/dev/null; then return 1; fi
    echo "Error: Cannot determine registration of $SERVICE ($status)." >&2
    exit 1
}

collect_app_pids() {
    local candidates pid command files status=0
    app_pids=()
    candidates=$(pgrep -u "$UID_NUM" -x DoorayBoard) || status=$?
    if [[ $status == 1 ]]; then return; fi
    if [[ $status != 0 ]]; then echo 'Error: Process lookup failed.' >&2; exit 1; fi
    for pid in $candidates; do
        if ! command=$(ps -ww -p "$pid" -o command=); then
            if kill -0 "$pid" 2>/dev/null; then echo "Error: Cannot inspect PID $pid." >&2; exit 1; fi
            continue
        fi
        if [[ $command == "$APP_BIN" || $command == "$APP_BIN "* ]]; then
            app_pids+=("$pid")
        elif [[ $command != /* ]]; then
            # Relative argv[0] alone cannot distinguish this bundle from another checkout.
            if ! files=$(lsof -nP -a -p "$pid" -d txt -Fn 2>/dev/null); then
                if kill -0 "$pid" 2>/dev/null; then echo "Error: Cannot resolve PID $pid." >&2; exit 1; fi
                continue
            fi
            if grep -Fxq "n$APP_BIN" <<< "$files"; then app_pids+=("$pid"); fi
        fi
    done
}

stop_dooray_board() {
    local -a app_pids
    local signal pid attempts
    if service_registered; then
        launchctl bootout "$SERVICE" || echo 'Checking registration after bootout failure.' >&2
        if service_registered; then echo "Error: $SERVICE is still registered." >&2; exit 1; fi
    fi
    collect_app_pids
    for signal in TERM KILL; do
        if [[ ${#app_pids[@]} == 0 ]]; then return 0; fi
        for pid in "${app_pids[@]}"; do kill -"$signal" "$pid" 2>/dev/null || true; done
        attempts=10
        if [[ $signal == KILL ]]; then attempts=5; fi
        while (( attempts > 0 )); do
            sleep 0.2
            collect_app_pids
            if [[ ${#app_pids[@]} == 0 ]]; then return 0; fi
            attempts=$((attempts - 1))
        done
    done
    echo "Error: $APP_BIN is still running." >&2
    exit 1
}
