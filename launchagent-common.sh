#!/usr/bin/env bash
LABEL=io.github.ddangjin.dooray-board
PLIST_PATH="$HOME/Library/LaunchAgents/$LABEL.plist"
APP_DIR=/Applications/DoorayBoard.app
APP_BIN="$APP_DIR/Contents/MacOS/DoorayBoard"
UID_NUM=$(id -u)
DOMAIN="gui/$UID_NUM"
SERVICE="$DOMAIN/$LABEL"

# Serialize validation, service/file changes, and EXIT rollback across checkouts.
# Lock the directory rather than the plist, which installation replaces.
mkdir -p "${PLIST_PATH%/*}"
exec 9< "${PLIST_PATH%/*}"
/usr/bin/perl -MFcntl=:flock -e '
    open my $directory, "<&=9" or die "Cannot use the LaunchAgents directory handle: $!\n";
    flock $directory, LOCK_EX | LOCK_NB or die "Cannot lock the LaunchAgents directory: $!\n";
' || exit 1

if [[ -L $PLIST_PATH || ( -e $PLIST_PATH && ! -f $PLIST_PATH ) ]]; then
    echo "Error: Invalid LaunchAgent path: $PLIST_PATH" >&2
    exit 1
fi
if [[ -f $PLIST_PATH ]] &&
    [[ $(plutil -extract Label raw -expect string -n -o - "$PLIST_PATH" 2>/dev/null && printf .) != "$LABEL." ]]; then
    echo "Error: Refusing to modify a LaunchAgent without Label $LABEL at $PLIST_PATH." >&2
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

read_service_registration() {
    local info line status=0
    registered=0
    info=$(launchctl print "$SERVICE" 2>/dev/null) || status=$?
    if [[ $status == 0 ]]; then
        while IFS= read -r line; do
            line=${line#"${line%%[![:space:]]*}"}
            if [[ $line == 'path = '* ]]; then
                line=${line#path = }
                if [[ $line == "$PLIST_PATH" || $line -ef "$PLIST_PATH" ]]; then
                    registered=1
                    return 0
                fi
                break
            fi
        done <<< "$info"
        echo "Error: $SERVICE is not registered from $PLIST_PATH." >&2
        return 1
    fi
    # launchd reports 113 for an unknown service. A missing GUI domain is not success.
    if [[ $status == 113 ]] && launchctl print "$DOMAIN" >/dev/null; then return 0; fi
    echo "Error: Cannot determine registration of $SERVICE ($status)." >&2
    return 1
}

unregister_dooray_board() {
    launchctl bootout "$SERVICE" || echo 'Checking registration after bootout failure.' >&2
    read_service_registration || return 1
    if (( registered )); then
        echo "Error: $SERVICE is still registered." >&2
        return 1
    fi
}

collect_app_pids() {
    local candidates pid files line status=0
    app_pids=()
    candidates=$(pgrep -u "$UID_NUM" -x DoorayBoard) || status=$?
    if [[ $status == 1 ]]; then return 0; fi
    if [[ $status != 0 ]]; then echo 'Error: Process lookup failed.' >&2; return 1; fi
    for pid in $candidates; do
        # argv[0] may be a symlink, or may claim the path of a different executable.
        if ! files=$(lsof -nP -a -p "$pid" -d txt -Fn 2>/dev/null); then
            if kill -0 "$pid" 2>/dev/null; then echo "Error: Cannot resolve PID $pid." >&2; return 1; fi
            continue
        fi
        while IFS= read -r line; do
            if [[ $line == n/* && ( ${line:1} == "$APP_BIN" || ${line:1} -ef "$APP_BIN" ) ]]; then
                app_pids+=("$pid")
                break
            fi
        done <<< "$files"
    done
}

confirm_dooray_board_stopped() {
    local -a app_pids
    collect_app_pids || return 1
    if [[ ${#app_pids[@]} != 0 ]]; then
        echo "Error: $APP_BIN is still running." >&2
        return 1
    fi
}

stop_dooray_board() {
    local -a app_pids
    local signal pid attempts
    read_service_registration || exit 1
    collect_app_pids || exit 1
    if (( registered )); then
        unregister_dooray_board || exit 1
        # bootout may have removed the process; never signal the preflight PIDs.
        collect_app_pids || exit 1
    fi
    for signal in TERM KILL; do
        if [[ ${#app_pids[@]} == 0 ]]; then return 0; fi
        for pid in "${app_pids[@]}"; do kill -"$signal" "$pid" 2>/dev/null || true; done
        attempts=10
        if [[ $signal == KILL ]]; then attempts=5; fi
        while (( attempts > 0 )); do
            sleep 0.2
            collect_app_pids || exit 1
            if [[ ${#app_pids[@]} == 0 ]]; then return 0; fi
            attempts=$((attempts - 1))
        done
    done
    echo "Error: $APP_BIN is still running." >&2
    exit 1
}
