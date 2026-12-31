#!/usr/bin/env bash
source ./lifecycle-paths.sh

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

# Use the same directory inode as build.sh and UpdateBundleSwap, including
# when the bundle is temporarily missing. Hold it through EXIT rollback.
exec 10< "${APP_DIR%/*}"
/usr/bin/perl -MFcntl=:flock -e '
    open my $directory, "<&=10" or die "Cannot use the installation directory handle: $!\n";
    flock $directory, LOCK_EX | LOCK_NB
        or die "Cannot lock the installation directory: $! Retry after the build or update finishes.\n";
' || exit 1

launchagent_program_is_ours() {
    /usr/bin/perl -MCwd=abs_path -e '
        local $/;
        my $program = <STDIN>;
        exit 1 unless defined($program) && $program =~ m{^/} && $program !~ /\0/;
        # A stale registration may name the exact executable after its bundle was removed.
        exit 0 if $program eq $ARGV[0];
        my $target = abs_path($ARGV[0]);
        exit(!(defined($target) && -f $program && -x _ && (abs_path($program) // "") eq $target));
    ' "$APP_BIN"
}

launchagent_is_ours() {
    local plist=$1 program_key=Program count index
    [[ $(plutil -extract Label raw -expect string -n -o - "$plist" 2>/dev/null && printf .) == "$LABEL." ]] || return 1
    # Program takes precedence, but malformed arguments still make the job unsafe to restore.
    if plutil -type ProgramArguments "$plist" >/dev/null 2>&1; then
        count=$(plutil -extract ProgramArguments raw -expect array -o - "$plist" 2>/dev/null) || return 1
        (( count > 0 )) || return 1
        for ((index=0; index<count; index++)); do
            plutil -extract "ProgramArguments.$index" raw -expect string -o /dev/null "$plist" 2>/dev/null || return 1
        done
    fi
    if ! plutil -type Program "$plist" >/dev/null 2>&1; then program_key=ProgramArguments.0; fi
    plutil -extract "$program_key" raw -expect string -n -o - "$plist" 2>/dev/null |
        launchagent_program_is_ours
}

app_matches_original() {
    local bundle=$1 executable="$1/Contents/MacOS/DoorayBoard"
    if [[ -z $app_identity ]]; then ! path_exists "$bundle"; return; fi
    dooray_bundle_is_ours "$bundle" "$LABEL" && path_matches_identity "$bundle" "$app_identity" || return 1
    if [[ -z $app_bin_identity ]]; then ! path_exists "$executable"; return; fi
    [[ -f $executable ]] && path_matches_identity "$executable" "$app_bin_identity"
}

require_stop_target() {
    if ! app_matches_original "$APP_DIR"; then
        echo "Error: The app or executable at $APP_DIR changed during installation or removal." >&2
        return 1
    fi
}

plist_identity=
app_identity=
app_bin_identity=
if [[ -L $PLIST_PATH || ( -e $PLIST_PATH && ! -f $PLIST_PATH ) ]]; then
    echo "Error: Invalid LaunchAgent path: $PLIST_PATH" >&2
    exit 1
fi
if path_exists "$PLIST_PATH"; then
    if ! plist_identity=$(path_identity "$PLIST_PATH") || ! launchagent_is_ours "$PLIST_PATH"; then
        echo "Error: Refusing to modify $PLIST_PATH: expected Label $LABEL and a program pointing to $APP_BIN." >&2
        exit 1
    fi
fi
if path_exists "$APP_DIR"; then
    if ! app_identity=$(path_identity "$APP_DIR") ||
        { path_exists "$APP_BIN" && ! app_bin_identity=$(path_identity "$APP_BIN"); } ||
        ! app_matches_original "$APP_DIR"; then
        echo "Error: Refusing to modify a link or unrelated bundle at $APP_DIR." >&2
        exit 1
    fi
fi

launchagent_arguments_match() {
    local plist=$1 key=Program count=1 index=0 argument value
    shift
    if plutil -type ProgramArguments "$plist" >/dev/null 2>&1; then
        count=$(plutil -extract ProgramArguments raw -expect array -o - "$plist" 2>/dev/null) || return 1
        key=ProgramArguments.0
    fi
    (( $# == count )) || return 1
    for argument do
        # The marker preserves any final newlines. A value that cannot be compared
        # to one line in launchctl's diagnostic output must not be guessed.
        value=$(plutil -extract "$key" raw -expect string -n -o - "$plist" 2>/dev/null && printf .) || return 1
        [[ $value == "$argument." ]] || return 1
        index=$((index + 1))
        key=ProgramArguments.$index
    done
}

launchagent_startup_matches() {
    local plist=$1 properties=$2 recovery=$3 flag key live saved
    local token='[[:alnum:]]+([-/ ][[:alnum:]]+)*'
    # An empty properties row represents no flags; a different format does not.
    [[ -z $properties || $properties =~ ^$token(\ \|\ $token)*$ ]] || return 1
    for key in KeepAlive RunAtLoad; do
        case $key in
            KeepAlive) flag=keepalive ;;
            RunAtLoad) flag=runatload ;;
        esac
        live=false
        if [[ " | $properties | " == *" | $flag | "* ]]; then live=true; fi
        saved=false
        if [[ $key == KeepAlive && $recovery == 1 ]]; then
            # A successful-exit condition must not coexist with unconditional keepalive.
            [[ $(plutil -extract KeepAlive raw -expect dictionary -o - "$plist" 2>/dev/null) == SuccessfulExit &&
               $(plutil -extract KeepAlive.SuccessfulExit raw -expect bool -o - "$plist" 2>/dev/null) == false ]] || return 1
        elif plutil -type "$key" "$plist" >/dev/null 2>&1; then
            saved=$(plutil -extract "$key" raw -expect bool -o - "$plist" 2>/dev/null) || return 1
        fi
        [[ $saved == "$live" ]] || return 1
    done
}

launchagent_throttle_matches() {
    local plist=$1 runtime=$2 saved=10
    # launchd.plist(5) specifies a 10-second interval when the key is absent.
    if plutil -type ThrottleInterval "$plist" >/dev/null 2>&1; then
        saved=$(plutil -extract ThrottleInterval raw -expect integer -o - "$plist" 2>/dev/null) || return 1
    fi
    [[ $runtime =~ ^[1-9][0-9]*$ && $saved == "$runtime" ]]
}

launchagent_configuration_matches() {
    local plist=$1 spawn_type=$2
    # Allow omitted defaults and either executable spelling, but reject unknown
    # keys: launchctl print may omit settings that rollback would change.
    # Aqua is the GUI domain queried here.
    plutil -convert json -o - "$plist" 2>/dev/null | /usr/bin/perl -MJSON::PP -e '
        local $/;
        my $job = eval { decode_json(<STDIN>) };
        exit 1 unless ref($job) eq "HASH";
        my %supported = map { $_ => 1 } qw(
            Label Program ProgramArguments RunAtLoad KeepAlive ThrottleInterval ProcessType LimitLoadToSessionType
        );
        exit 1 if grep { !$supported{$_} } keys %$job;
        if (exists $job->{LimitLoadToSessionType}) {
            my $session = $job->{LimitLoadToSessionType};
            exit 1 unless defined($session) && !ref($session) && $session eq "Aqua";
        }
        if (exists $job->{ProcessType}) {
            my $type = $job->{ProcessType};
            exit(!(defined($type) && !ref($type) && $type eq "Interactive" && $ARGV[0] =~ /^interactive \([0-9]+\)$/));
        }
        exit !($ARGV[0] eq "" || $ARGV[0] =~ /^(?:default|daemon) \([0-9]+\)$/);
    ' "$spawn_type" || return 1
    launchagent_is_ours "$plist"
}

read_service_registration() {
    local rollback_plist=${1-} info line path= program= has_program=0 status=0
    local has_arguments=0 in_arguments=0 malformed_arguments=0
    local properties= property_rows=0 conditional_startup=0 in_event_triggers=0 recovery=0
    local runtime= runtime_rows=0 base_runtime= base_runtime_rows=0
    local spawn_type= spawn_type_rows=0 custom_configuration=0 in_job_environment=0
    local pid= pid_rows=0
    local -a arguments=()
    registered=0
    registered_pid=
    registered_program=
    info=$(launchctl print "$SERVICE" 2>/dev/null) || status=$?
    if [[ $status == 0 ]]; then
        # Only job-level fields identify the job. Nested entries are arguments or other settings.
        while IFS= read -r line; do
            if (( in_arguments )); then
                case $line in
                    $'\t}') in_arguments=0; continue ;;
                    $'\t\t'*)
                        if [[ -n $rollback_plist || ${#arguments[@]} == 0 ]]; then arguments+=("${line:2}"); fi
                        continue ;;
                    *) malformed_arguments=1; in_arguments=0 ;;
                esac
            fi
            if (( in_job_environment )); then
                # The job's environment includes these launchd-injected entries.
                # A PATH in this block is a job override, unlike the default PATH.
                case $line in
                    $'\t}') in_job_environment=0 ;;
                    $'\t\tOSLogRateLimit => 64'|$'\t\tXPC_SERVICE_NAME => '"$LABEL") ;;
                    *) custom_configuration=1 ;;
                esac
                continue
            fi
            case $line in
                $'\tpath = '*) path=${line#$'\tpath = '} ;;
                $'\tprogram = '*) program=${line#$'\tprogram = '}; has_program=1 ;;
                $'\tpid = '*)
                    pid_rows=$((pid_rows + 1))
                    pid=${line#$'\tpid = '} ;;
                $'\targuments = {')
                    if (( has_arguments )); then malformed_arguments=1; fi
                    has_arguments=1
                    in_arguments=1 ;;
                $'\targuments = '*) malformed_arguments=1 ;;
                $'\tproperties = '*)
                    property_rows=$((property_rows + 1))
                    properties=${line#$'\tproperties = '} ;;
                $'\tminimum runtime = '*)
                    runtime_rows=$((runtime_rows + 1))
                    runtime=${line#$'\tminimum runtime = '} ;;
                $'\tbase minimum runtime = '*)
                    base_runtime_rows=$((base_runtime_rows + 1))
                    base_runtime=${line#$'\tbase minimum runtime = '} ;;
                $'\tspawn type = '*)
                    spawn_type_rows=$((spawn_type_rows + 1))
                    spawn_type=${line#$'\tspawn type = '} ;;
                $'\tenvironment = {')
                    if [[ -n $rollback_plist ]]; then in_job_environment=1; fi ;;
                $'\tworking directory = '*|$'\troot directory = '*|$'\tstdin path = '*|$'\tstdout path = '*|$'\tstderr path = '*)
                    # An override can remain loaded after its key disappears from disk.
                    custom_configuration=1 ;;
                $'\tsemaphores = {')
                    # Only the installer's exact, single restart condition is restorable.
                    if (( ! recovery )) && IFS= read -r line && [[ $line == $'\t\tsuccessful exit => 0' ]] &&
                       IFS= read -r line && [[ $line == $'\t}' ]]; then
                        recovery=1
                    else
                        conditional_startup=1
                    fi ;;
                $'\tevent triggers = {') in_event_triggers=1 ;;
                $'\t}') in_event_triggers=0 ;;
                $'\t\tcom.apple.launchd.PathState => {')
                    if (( in_event_triggers )); then conditional_startup=1; fi ;;
            esac
        done <<< "$info"
        if [[ $path != "$PLIST_PATH" && ! $path -ef "$PLIST_PATH" ]]; then
            echo "Error: $SERVICE is not registered from $PLIST_PATH." >&2
            return 1
        fi
        # The loaded definition can differ from the plist that now occupies its path.
        # Prefer Program when launchd reports it; otherwise use the first ProgramArguments entry.
        if (( ! has_program )); then program=${arguments[0]-}; fi
        if ! printf '%s' "$program" | launchagent_program_is_ours; then
            echo "Error: Refusing to modify $SERVICE: expected a loaded program pointing to $APP_BIN." >&2
            return 1
        fi
        if [[ -n $rollback_plist ]]; then
            if [[ ! -f $rollback_plist ]]; then
                echo "Error: Cannot replace $SERVICE without its previous plist." >&2
                return 1
            fi
            # A Program-only job has no explicit argv in the plist or print output.
            if (( ! has_arguments )); then arguments=("$program"); fi
            # Do not rebuild a plist from diagnostic text or print argument values.
            if (( in_arguments || malformed_arguments || ${#arguments[@]} == 0 )) ||
               ! launchagent_arguments_match "$rollback_plist" "${arguments[@]}"; then
                echo "Error: Cannot verify the previous LaunchAgent arguments against $PLIST_PATH. No registration changes were made." >&2
                return 1
            fi
            if (( property_rows != 1 || conditional_startup )) ||
               ! launchagent_startup_matches "$rollback_plist" "$properties" "$recovery"; then
                echo "Error: Cannot verify the previous LaunchAgent startup policy against $PLIST_PATH. No registration changes were made." >&2
                return 1
            fi
            # Refuse ambiguous diagnostics rather than assume which runtime a
            # later bootstrap would reproduce when launchd reports two values.
            if (( runtime_rows != 1 || base_runtime_rows > 1 )) ||
               { (( base_runtime_rows == 1 )) && [[ $base_runtime != "$runtime" ]]; } ||
               ! launchagent_throttle_matches "$rollback_plist" "$runtime"; then
                echo "Error: Cannot verify the previous LaunchAgent restart throttle against $PLIST_PATH. No registration changes were made." >&2
                return 1
            fi
            if (( custom_configuration || in_job_environment || spawn_type_rows > 1 )) ||
               ! launchagent_configuration_matches "$rollback_plist" "$spawn_type"; then
                echo "Error: Cannot verify the previous LaunchAgent configuration against $PLIST_PATH. No registration changes were made." >&2
                return 1
            fi
        fi
        registered=1
        registered_program=$program
        if (( pid_rows == 1 )) && [[ $pid =~ ^[1-9][0-9]*$ ]]; then registered_pid=$pid; fi
        return 0
    fi
    # launchd reports 113 for an unknown service. A missing GUI domain is not success.
    if [[ $status == 113 ]] && launchctl print "$DOMAIN" >/dev/null; then return 0; fi
    echo "Error: Cannot determine registration of $SERVICE ($status)." >&2
    return 1
}

unregister_dooray_board() {
    local expected_registered=$registered
    require_stop_target || return 1
    # Process and filesystem checks can outlive the job they examined. Recheck
    # the loaded definition at the point of use; launchctl has no conditional bootout.
    read_service_registration "${1-}" || return 1
    if (( registered != expected_registered )); then
        echo "Error: Registration of $SERVICE changed. No registration changes were made." >&2
        return 1
    fi
    if (( ! registered )); then return 0; fi
    bootout_verified_job
}

bootout_verified_job() {
    # bootout can return before launchd finishes removing the job. Outlast launchd's
    # default 20-second exit timeout, after which it kills an app that has not quit.
    local attempts=125
    launchctl bootout "$SERVICE" || echo 'Checking registration after bootout failure.' >&2
    while read_service_registration; do
        if (( ! registered )); then return 0; fi
        if (( --attempts == 0 )); then
            echo "Error: $SERVICE is still registered." >&2
            return 1
        fi
        sleep 0.2
    done
    return 1
}

app_pid_matches_executable() {
    local pid=$1 managed_pid=${2-} files line device= inode= name= found_identity=0 same_site=0
    [[ -n $app_bin_identity ]] || return 1
    # Only the validated mapped inode authorizes a direct signal. A different
    # inode reported at our path could be the previous installation after an update.
    if files=$(lsof -nP -a -p "$pid" -d txt -FfDin 2>/dev/null); then
        while IFS= read -r line; do
            case $line in
                f*)
                    if [[ $device =~ ^0x[[:xdigit:]]+$ && $inode =~ ^[0-9]+$ ]]; then
                        found_identity=1
                        if [[ "$((device)):$inode" == "$app_bin_identity" ]]; then return 0; fi
                        if [[ $name == "$APP_BIN" ]]; then same_site=1; fi
                    fi
                    device= inode= name= ;;
                D*) device=${line:1} ;;
                i*) inode=${line:1} ;;
                n*) name=${line:1} ;;
            esac
        done <<< "$files"$'\nf'
        if (( same_site )) && [[ $pid != "$managed_pid" ]]; then
            require_stop_target || return 2
            echo "Error: PID $pid maps a different executable at $APP_BIN. Quit the previous DoorayBoard instance before retrying." >&2
            return 2
        fi
        if (( found_identity )); then return 1; fi
    fi
    if kill -0 "$pid" 2>/dev/null; then echo "Error: Cannot resolve PID $pid." >&2; return 2; fi
    return 1
}

collect_app_pids() {
    local managed_pid=${1-} candidates pid status=0
    app_pids=()
    candidates=$(pgrep -u "$UID_NUM" -x DoorayBoard) || status=$?
    if [[ $status == 1 ]]; then require_stop_target; return; fi
    if [[ $status != 0 ]]; then echo 'Error: Process lookup failed.' >&2; return 1; fi
    for pid in $candidates; do
        if app_pid_matches_executable "$pid" "$managed_pid"; then
            app_pids+=("$pid")
        elif [[ $? == 2 ]]; then
            return 1
        fi
    done
    require_stop_target
}

confirm_dooray_board_stopped() {
    local -a app_pids
    collect_app_pids || return 1
    if [[ ${#app_pids[@]} != 0 ]]; then
        echo "Error: $APP_BIN is still running." >&2
        return 1
    fi
}

report_stop_failure() {
    if (( $1 )); then
        echo "The LaunchAgent remains unregistered." >&2
    else
        echo "No registration changes were made." >&2
    fi
    echo "Verify that DoorayBoard has stopped, then rerun ${0##*/}." >&2
}

stop_dooray_board() {
    local -a app_pids
    local signal pid attempts registration_removed=0
    read_service_registration "${1-}" || exit 1
    # Rollback needs the registration observed during this stop's preflight.
    previously_registered=$registered
    # Only the verified job's own PID can be left for launchd to stop.
    # After bootout, the same PID must pass the ordinary, unexempted check.
    collect_app_pids "$registered_pid" || { report_stop_failure 0; exit 1; }
    unregister_dooray_board "${1-}" || exit 1
    if (( previously_registered )); then
        registration_removed=1
        # bootout may have removed the process; never signal the preflight PIDs.
        collect_app_pids || { report_stop_failure 1; exit 1; }
    fi
    for signal in TERM KILL; do
        if [[ ${#app_pids[@]} == 0 ]]; then return 0; fi
        for pid in "${app_pids[@]}"; do
            # Other checks or signals can outlive a candidate. Recheck each target
            # immediately before signaling; the PID-based kill still isn't atomic with this check.
            if app_pid_matches_executable "$pid"; then
                require_stop_target || { report_stop_failure "$registration_removed"; exit 1; }
                kill -"$signal" "$pid" 2>/dev/null || true
            elif [[ $? == 2 ]]; then
                report_stop_failure "$registration_removed"
                exit 1
            fi
        done
        attempts=10
        if [[ $signal == KILL ]]; then attempts=5; fi
        while (( attempts > 0 )); do
            sleep 0.2
            collect_app_pids || { report_stop_failure "$registration_removed"; exit 1; }
            if [[ ${#app_pids[@]} == 0 ]]; then return 0; fi
            attempts=$((attempts - 1))
        done
    done
    echo "Error: $APP_BIN is still running." >&2
    report_stop_failure "$registration_removed"
    exit 1
}
