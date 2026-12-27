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

read_service_registration
was_registered=$registered
restorable=0
if (( was_registered )) && read_service_registration "$PLIST_PATH" 2>/dev/null; then
    restorable=1
fi

app_stage=
plist_stage=
stop_started=0
stopped=0
committed=0
interrupted=0

move_to_empty_path() {
    local source=$1 destination=$2
    [[ ! -e $destination && ! -L $destination ]] &&
        mv -hn "$source" "$destination" &&
        [[ ! -e $source && ! -L $source ]]
}

cleanup_uninstall() {
    local result=$? rollback_failed=0 stage
    trap - EXIT
    trap '' HUP INT TERM
    if (( stopped && ! committed )); then
        echo "Error: Uninstall could not remove both installed paths." >&2
        if [[ -n $app_stage && -e $app_stage/bundle ]]; then
            if ! move_to_empty_path "$app_stage/bundle" "$APP_DIR"; then
                echo "Error: Could not restore $APP_DIR. Recovery bundle retained in $app_stage." >&2
                app_stage=
                rollback_failed=1
            fi
        fi
        if [[ -n $plist_stage && -e $plist_stage/job.plist ]]; then
            if ! move_to_empty_path "$plist_stage/job.plist" "$PLIST_PATH"; then
                echo "Error: Could not restore $PLIST_PATH. Recovery plist retained in $plist_stage." >&2
                plist_stage=
                rollback_failed=1
            fi
        fi
    fi
    # An interruption can arrive after bootout but before stop returns. A normal
    # stop failure must not trigger rollback, and an interrupted stop is unproven.
    if (( ! committed && was_registered && ! rollback_failed && (stopped || (stop_started && interrupted)) )); then
        if ! read_service_registration; then
            echo "Error: Could not verify the current LaunchAgent registration; it was not re-registered. Check $PLIST_PATH." >&2
        elif (( ! registered )); then
            if (( ! restorable )); then
                echo "Error: The previous LaunchAgent definition could not be verified; it was not re-registered. Check $PLIST_PATH." >&2
            elif ! confirm_dooray_board_stopped; then
                echo "Error: Could not confirm DoorayBoard has stopped; the LaunchAgent was not re-registered." >&2
                report_stop_failure 1
            elif ! launchctl bootstrap "$DOMAIN" "$PLIST_PATH"; then
                echo "Error: Could not restore the previous LaunchAgent registration. Check $PLIST_PATH." >&2
            fi
        fi
    fi
    for stage in "$app_stage" "$plist_stage"; do
        if [[ -n $stage ]] && ! rm -rf "$stage"; then
            echo "Warning: Could not remove uninstall staging files at $stage." >&2
        fi
    done
    exit "$result"
}

trap cleanup_uninstall EXIT
trap 'interrupted=1; exit 129' HUP
trap 'interrupted=1; exit 130' INT
trap 'interrupted=1; exit 143' TERM

# Reserve private destinations on each target's own filesystem before changing
# the job. This detects unwritable installation directories even if the bundle
# contents themselves are writable.
if [[ -e $APP_DIR ]]; then app_stage=$(mktemp -d "$APP_DIR.removing.XXXXXX"); fi
if [[ -e $PLIST_PATH ]]; then plist_stage=$(mktemp -d "$PLIST_PATH.removing.XXXXXX"); fi
stop_started=1
stop_dooray_board
stopped=1

# Keep both items intact until both original paths have been removed. Recursive
# deletion can partly succeed, so only purge stage contents after committing.
if [[ -n $app_stage ]]; then move_to_empty_path "$APP_DIR" "$app_stage/bundle"; fi
if [[ -n $plist_stage ]]; then move_to_empty_path "$PLIST_PATH" "$plist_stage/job.plist"; fi
committed=1

echo "Removed LaunchAgent plist and $APP_DIR from their installed paths."
echo "ServiceManagement login items were not changed. See docs/USAGE.md for removal steps."
echo ""
echo "Optional cleanup commands (only if no other copy needs these settings or logs):"
echo "  defaults delete ${LABEL} 2>/dev/null || true"
echo "  rm -f \"$HOME/Library/Logs/dooray-board.log\""
