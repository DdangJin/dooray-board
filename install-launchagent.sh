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

migration_pid=
if (( $# )); then
    [[ $# == 2 && $1 == --migrate && $2 =~ ^[1-9][0-9]*$ ]] || exit 2
    migration_pid=$2
fi
read_service_registration
if [[ -n $migration_pid ]]; then
    [[ -n $plist_identity && $registered_pid == "$migration_pid" && -O $PLIST_PATH ]] || exit 0
else
    mkdir -p "$HOME/Library/Logs"
fi

stage=$(mktemp -d "$PLIST_PATH.XXXXXX")
staged="$stage/$LABEL.plist"
backup="$stage/previous.plist"
verified="$stage/verified.plist"
replacement="$stage/replacement.plist"
previously_registered=0
replacement_identity=
stop_started=0
stopped=0
bootstrap_started=0
restore_disabled=0
committed=0
interrupted=0

matches_plist() {
    [[ -f $1 ]] && path_matches_identity "$1" "$2" && cmp -s "$1" "$3" &&
        path_matches_identity "$1" "$2"
}

matches_original() {
    if [[ -z $plist_identity ]]; then ! path_exists "$PLIST_PATH"; return; fi
    matches_plist "$PLIST_PATH" "$plist_identity" "$verified"
}

require_plist() {
    if ! "$@"; then
        echo "Error: The LaunchAgent plist at $PLIST_PATH changed during installation." >&2
        return 1
    fi
}

restore_plist() {
    local withdrawn="$stage/withdrawn.plist"
    if matches_plist "$PLIST_PATH" "$replacement_identity" "$replacement"; then
        # Inspect the file actually moved before allowing staging cleanup.
        rename_exclusively "$PLIST_PATH" "$withdrawn" || return 1
        if ! matches_plist "$withdrawn" "$replacement_identity" "$replacement"; then
            rename_exclusively "$withdrawn" "$PLIST_PATH"
            return 1
        fi
    fi
    if path_exists "$backup"; then
        rename_exclusively "$backup" "$PLIST_PATH" || return 1
    fi
    require_plist matches_original
}

cleanup_install() {
    local result=$? rollback_failed=0 expected_job="$replacement"
    trap - EXIT
    trap '' HUP INT TERM
    if (( ! committed )); then
        if (( bootstrap_started )); then
            # Bootstrap may register a job even on error or interruption.
            # Do not boot out an intervening job just because it uses our label.
            if ! read_service_registration "$replacement" ||
                { (( registered )) && ! unregister_dooray_board "$replacement"; }; then
                rollback_failed=1
            fi
        fi
        if (( stopped || (stop_started && interrupted) )); then
            restore_plist || rollback_failed=1
        fi
        if (( previously_registered && ! rollback_failed && (stopped || (stop_started && interrupted)) )); then
            expected_job=$verified
            if read_service_registration "$verified"; then
                if (( ! registered )); then
                    if confirm_dooray_board_stopped; then
                        if require_plist matches_original; then
                            launchctl bootstrap "$DOMAIN" "$PLIST_PATH" || rollback_failed=1
                            require_plist matches_original || rollback_failed=1
                        else
                            rollback_failed=1
                        fi
                    else
                        report_stop_failure 1
                        rollback_failed=1
                    fi
                fi
            else
                rollback_failed=1
            fi
        fi
        # Disabling the label affects whichever job is registered now.
        if (( restore_disabled )) &&
            { ! read_service_registration "$expected_job" || ! launchctl disable "$SERVICE"; }; then
            rollback_failed=1
        fi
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
    <dict>
        <key>SuccessfulExit</key>
        <false/>
    </dict>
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
replacement_identity=$(path_identity "$staged")
cp -p "$staged" "$replacement"
if [[ -n $plist_identity ]]; then
    require_plist path_matches_identity "$PLIST_PATH" "$plist_identity"
    cp -Pp "$PLIST_PATH" "$verified"
    if [[ ! -f $verified || -L $verified ]] || ! launchagent_is_ours "$verified"; then
        echo "Error: Refusing to replace a changed LaunchAgent plist at $PLIST_PATH." >&2
        exit 1
    fi
fi
disabled=$(launchctl print-disabled "$DOMAIN")
is_disabled() {
    grep -Eq '^[[:space:]]*"io\.github\.ddangjin\.dooray-board" => (disabled|true)[[:space:]]*$' <<< "$disabled"
}
if [[ -n $migration_pid ]]; then
    if is_disabled; then exit 0; fi
    # Compare the whole typed definition, not just the label or executable.
    plutil -replace KeepAlive -bool YES -o "$stage/legacy.plist" "$staged"
    plutil -convert xml1 -o "$stage/current.plist" "$verified"
    cmp -s "$stage/legacy.plist" "$stage/current.plist" || exit 0
    app_pid_matches_executable "$migration_pid" || exit 0
    marker="$HOME/Library/Caches/$LABEL.migration.$app_bin_identity.$plist_identity"
    mkdir -p "$HOME/Library/Caches"
    require_stop_target
    read_service_registration "$verified"
    [[ $registered_pid == "$migration_pid" && $registered_program == "$APP_BIN" ]] || exit 0
    require_plist matches_original
    # A rollback starts the previous job again. Never loop on a failed replacement.
    mkdir "$marker" || exit 0
    previously_registered=1
    # Even a failed confirmation can follow a successful bootout.
    stopped=1
    bootout_verified_job
else
    require_plist matches_original
    stop_started=1
    stop_dooray_board "$verified"
    stopped=1
fi
require_plist matches_original
if [[ -n $plist_identity ]]; then
    rename_exclusively "$PLIST_PATH" "$backup"
    require_plist matches_plist "$backup" "$plist_identity" "$verified"
fi
rename_exclusively "$staged" "$PLIST_PATH"
require_plist matches_plist "$PLIST_PATH" "$replacement_identity" "$replacement"
if is_disabled; then
    restore_disabled=1
    launchctl enable "$SERVICE"
fi
for attempt in 1 2 3; do
    read_service_registration
    if (( registered )); then break; fi
    require_plist matches_plist "$PLIST_PATH" "$replacement_identity" "$replacement"
    bootstrap_started=1
    if launchctl bootstrap "$DOMAIN" "$PLIST_PATH"; then
        if [[ -n $plist_identity ]]; then
            require_plist matches_plist "$backup" "$plist_identity" "$verified"
        fi
        require_plist matches_plist "$PLIST_PATH" "$replacement_identity" "$replacement"
        if [[ -n $migration_pid ]]; then
            read_service_registration "$replacement"
            (( registered )) || exit 1
        fi
        committed=1
        if [[ -n $migration_pid ]]; then rmdir "$marker" || :; fi
        echo "Installed and registered LaunchAgent: $PLIST_PATH"
        exit 0
    fi
    require_plist matches_plist "$PLIST_PATH" "$replacement_identity" "$replacement"
    sleep 0.5
done
echo "Error: Could not register $SERVICE." >&2
exit 1
