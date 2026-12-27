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

was_registered=0
restorable=0
app_stage=
plist_stage=
verified_plist=
stop_started=0
stopped=0
committed=0
interrupted=0

app_matches_original() {
    if [[ -z $app_identity ]]; then ! path_exists "$1"; return; fi
    path_matches_identity "$1" "$app_identity" && dooray_bundle_is_ours "$1" "$LABEL"
}

plist_matches_original() {
    if [[ -z $plist_identity ]]; then ! path_exists "$1"; return; fi
    [[ -f $1 ]] && path_matches_identity "$1" "$plist_identity" && cmp -s "$1" "$verified_plist"
}

cleanup_uninstall() {
    local result=$? rollback_failed=0 stage
    trap - EXIT
    trap '' HUP INT TERM
    if (( committed )) &&
        { { [[ -n $app_stage ]] && ! app_matches_original "$app_stage/bundle"; } ||
          { [[ -n $plist_stage ]] && ! plist_matches_original "$plist_stage/job.plist"; } ||
          path_exists "$APP_DIR" || path_exists "$PLIST_PATH"; }; then
        echo "Error: An app or LaunchAgent path changed during removal." >&2
        committed=0
        result=1
    fi
    if (( stopped && ! committed )); then
        echo "Error: Uninstall could not remove both installed paths." >&2
        if [[ -n $app_stage ]] && path_exists "$app_stage/bundle"; then
            if ! rename_exclusively "$app_stage/bundle" "$APP_DIR"; then
                echo "Error: Could not restore $APP_DIR. Recovery bundle retained in $app_stage." >&2
                app_stage=
                rollback_failed=1
            fi
        fi
        if [[ -n $plist_stage ]] && path_exists "$plist_stage/job.plist"; then
            if ! rename_exclusively "$plist_stage/job.plist" "$PLIST_PATH"; then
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
            elif ! app_matches_original "$APP_DIR" || ! plist_matches_original "$PLIST_PATH"; then
                echo "Error: An app or LaunchAgent path changed; the LaunchAgent was not re-registered. Check $PLIST_PATH." >&2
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
    if (( committed && result == 0 )); then report_removal; fi
    exit "$result"
}

trap cleanup_uninstall EXIT
trap 'interrupted=1; exit 129' HUP
trap 'interrupted=1; exit 130' INT
trap 'interrupted=1; exit 143' TERM

# Reserve private destinations on each target's own filesystem before changing
# the job. This detects unwritable installation directories even if the bundle
# contents themselves are writable.
if [[ -n $app_identity ]]; then app_stage=$(mktemp -d "$APP_DIR.removing.XXXXXX"); fi
if [[ -n $plist_identity ]]; then
    plist_stage=$(mktemp -d "$PLIST_PATH.removing.XXXXXX")
    verified_plist="$plist_stage/verified.plist"
    cp "$PLIST_PATH" "$verified_plist"
    if ! launchagent_is_ours "$verified_plist"; then
        echo "Error: Refusing to remove a changed LaunchAgent plist at $PLIST_PATH." >&2
        exit 1
    fi
fi
if ! app_matches_original "$APP_DIR" || ! plist_matches_original "$PLIST_PATH"; then
    echo "Error: An app or LaunchAgent path changed before removal." >&2
    exit 1
fi
read_service_registration
was_registered=$registered
if (( was_registered )) && [[ -n $verified_plist ]] && read_service_registration "$verified_plist" 2>/dev/null; then
    restorable=1
fi
stop_started=1
stop_dooray_board
stopped=1

report_removal() {
    echo "Removed LaunchAgent plist and $APP_DIR from their installed paths."
    echo "ServiceManagement login items were not changed. See docs/USAGE.md for removal steps."
    echo ""
    echo "Optional cleanup commands (only if no other copy needs these settings or logs):"
    echo "  defaults delete ${LABEL} 2>/dev/null || true"
    echo "  rm -f \"$HOME/Library/Logs/dooray-board.log\""
}

# Keep both items intact until cleanup has inspected the objects that were
# actually moved. Recursive deletion can partly succeed and cannot be rolled back.
if [[ -n $app_stage ]]; then rename_exclusively "$APP_DIR" "$app_stage/bundle"; fi
if [[ -n $plist_stage ]]; then rename_exclusively "$PLIST_PATH" "$plist_stage/job.plist"; fi
committed=1
