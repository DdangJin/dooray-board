#!/bin/bash
set -euo pipefail
case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"
ROOT=$PWD
tmp=$(mktemp -d)
tmp=$(cd -P -- "$tmp" && pwd -P)
trap '/bin/rm -rf "$tmp"' EXIT
for name in $(git rev-parse --local-env-vars); do unset "$name"; done
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TEMPLATE_DIR=
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.com
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL

# The release workflow uses sha256sum, which stock macOS does not ship.
mkdir "$tmp/bin"
cat > "$tmp/bin/sha256sum" <<'SH'
#!/bin/bash
exec /usr/bin/shasum -a 256 "$@"
SH
chmod +x "$tmp/bin/sha256sum"
export PATH="$tmp/bin:$PATH"

selected_group=all selected_command= selected_scenario= selected_units= results=
usage() {
    printf 'Usage: %s [--units ID[,ID...] | --group {install|distribution|other} | {install-launchagent|uninstall} scenario]\n' "$0" >&2
    printf 'Unit IDs: launch bundle scanner cli version dmg sign publish updater voiceover\n' >&2
    exit 2
}
if [[ $# == 2 && $1 == --group && ( $2 == install || $2 == distribution || $2 == other ) ]]; then
    selected_group=$2
elif [[ $# == 2 && $1 == --units ]]; then
    [[ $2 =~ ^[a-z]+(,[a-z]+)*$ ]] || usage
    IFS=, read -r -a units <<< "$2"
    selected_units=,
    for unit in "${units[@]}"; do
        case $unit in launch|bundle|scanner|cli|version|dmg|sign|publish|updater|voiceover) ;; *) usage ;; esac
        [[ $selected_units != *",$unit,"* ]] || usage
        selected_units="$selected_units$unit,"
    done
elif [[ $# == 2 && ( $1 == install-launchagent || $1 == uninstall ) ]]; then
    selected_command=$1 selected_scenario=$2
elif [[ $# != 0 ]]; then
    usage
fi
selected() {
    if [[ -n $selected_units ]]; then
        [[ $selected_units == *",$2,"* ]]
    else
        [[ $selected_group == all || $selected_group == "$1" ]]
    fi
}
if [[ -z $selected_command ]]; then
    fixture_jobs=${LIFECYCLE_JOBS-4}
    if [[ $fixture_jobs != [1-8] ]]; then
        echo 'LIFECYCLE_JOBS must be an integer from 1 to 8.' >&2
        exit 2
    fi
    if selected distribution publish; then
        command -v jq >/dev/null || { echo 'jq is required for the release publication tests.' >&2; exit 1; }
    fi
    if [[ -n $selected_units && -n ${LIFECYCLE_RESULTS:-} ]]; then
        results=$LIFECYCLE_RESULTS
        mkdir -p -- "$results"
        for unit in "${units[@]}"; do /bin/rm -f -- "$results/$unit.ms"; done
        mkdir "$tmp/timing"
    fi
fi
prepare_launch_fixture() {
export sandbox="$1/launch" HOME="$1/home" TMPDIR="$1/tmp"
export PATH="$sandbox/bin:$PATH" applications="$sandbox/applications"
mkdir -p "$sandbox/bin" "$applications" "$HOME/Library/LaunchAgents" "$TMPDIR"
cd "$sandbox"
for script in install-launchagent.sh uninstall.sh launchagent-common.sh lifecycle-paths.sh; do
    [[ -f $ROOT/$script ]] || continue
    sed -e 's|/Applications/|$applications/|g' \
        -e 's|$(pgrep |$("$sandbox/bin/pgrep" |g' -e 's|$(ps |$("$sandbox/bin/ps" |g' \
        -e 's|$(lsof |$("$sandbox/bin/lsof" |g' -e 's|/usr/bin/ruby|ruby|' "$ROOT/$script" > "$script"
done
cat > bin/stub <<'STUB'
#!/bin/bash
cd -- "$sandbox" || exit 90
echo "${0##*/} $*" >> "$sandbox/events"
exchange_stop_target() {
    local app="$applications/DoorayBoard.app"
    [[ -d $app && ! -L $app && ! -e stop-exchanged ]] || exit 90
    case $SCENARIO in
        stop-app-before-bootout|stop-app-before-TERM)
            /bin/mv -h "$app" displaced-stop.app
            /bin/mv -h foreign-stop.app "$app" ;;
        stop-binary-before-TERM|stop-binary-before-KILL)
            /bin/mv -h "$app/Contents/MacOS/DoorayBoard" displaced-stop-executable
            /bin/mv -h replacement-stop-executable "$app/Contents/MacOS/DoorayBoard" ;;
        stop-metadata-before-bootout)
            cat foreign-stop.app/Contents/Info.plist > "$app/Contents/Info.plist" ;;
        *) exit 90 ;;
    esac
    touch stop-exchanged
}
exchange_install_plist() {
    local path=$1 saved=$2
    [[ $path == "$HOME/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist" ]] || exit 90
    /bin/mv -h "$path" "$HOME/Library/LaunchAgents/$saved"
    /bin/mv -h "$HOME/Library/LaunchAgents/foreign.plist" "$path"
}
case ${0##*/} in
    launchctl)
        case $1 in
            print) [[ $SCENARIO != domain ]] || exit 1
                if [[ $2 == */*/* ]]; then
                    if [[ -e fail-next-lookup ]]; then /bin/rm fail-next-lookup; exit 5; fi
                    [[ -e registered ]] || exit 113
                    printf '%s = {\n\tpath = %s\n' "$2" "$(<registered-path)"
                    if [[ $(<registered) == original ]]; then
                        if [[ -f registered-program ]]; then
                            printf '\tprogram = %s\n' "$(<registered-program)"
                        fi
                        if [[ -f registered-arguments ]]; then
                            printf '\targuments = {\n'
                            while IFS= read -r argument; do printf '\t\t%s\n' "$argument"; done < registered-arguments
                            printf '\t}\n'
                        elif [[ -f registered-argument-zero ]]; then
                            printf '\targuments = {\n\t\t%s\n\t\t--quiet\n\t}\n' "$(<registered-argument-zero)"
                        fi
                        if [[ -f registered-runtime ]]; then cat registered-runtime; fi
                        if [[ -f registered-directory ]]; then printf '\tworking directory = %s\n' "$(<registered-directory)"; fi
                        if [[ -f registered-spawn-type ]]; then printf '\tspawn type = %s\n' "$(<registered-spawn-type)"; fi
                        if [[ -f registered-policy-evidence ]]; then cat registered-policy-evidence; fi
                        if [[ $SCENARIO == bootstrap-schema-managed* ]]; then
                            printf '\tinherited environment = {\n\t\tFIXTURE_INHERITED => synthetic inherited\n\t}\n'
                            printf '\tdefault environment = {\n\t\tPATH => /usr/bin:/bin:/usr/sbin:/sbin\n\t}\n'
                            printf '\tenvironment = {\n\t\tOSLogRateLimit => 64\n\t\tXPC_SERVICE_NAME => %s\n' "${2##*/}"
                            if [[ -f registered-environment ]]; then cat registered-environment; fi
                            printf '\t}\n'
                        fi
                        if [[ -f registered-properties ]]; then
                            printf '\tproperties = %s\n' "$(<registered-properties)"
                        fi
                        if [[ -f registered-pid ]]; then printf '\tpid = %s\n' "$(<registered-pid)"; fi
                    else
                        printf '\targuments = {\n\t\t%s\n\t}\n' "$applications/DoorayBoard.app/Contents/MacOS/DoorayBoard"
                        printf '\tsemaphores = {\n\t\tsuccessful exit => 0\n\t}\n'
                        printf '\tproperties = runatload | inferred program\n\tminimum runtime = 5\n\tspawn type = interactive (4)\n'
                    fi
                    printf '}\n'
                fi ;;
            bootout) [[ $2 == "gui/$(id -u)/io.github.ddangjin.dooray-board" ]] || exit 90
                [[ $SCENARIO != bootout ]] || exit 5
                # launchd can report success while the job is still being torn down.
                if [[ $SCENARIO == slow-bootout ]]; then echo 3 > unregistering; exit 0; fi
                rm -f "$sandbox/registered" "$sandbox/registered-arguments" "$sandbox/registered-properties" \
                    "$sandbox/registered-policy-evidence" "$sandbox/registered-runtime" \
                    "$sandbox/registered-directory" "$sandbox/registered-spawn-type" "$sandbox/registered-environment"
                if [[ $SCENARIO == install-plist-after-stop || $SCENARIO == install-plist-same-bytes ]]; then
                    exchange_install_plist "$(<registered-path)" displaced.plist
                elif [[ $SCENARIO == install-plist-in-place ]]; then
                    cat original-foreign.plist > "$(<registered-path)"
                fi
                if [[ $SCENARIO == migrate-lookup ]]; then touch fail-next-lookup; fi
                if [[ $SCENARIO == signal-bootout* ]]; then
                    [[ $PPID == "${FIXTURE_TARGET_PID:-}" ]] || exit 90
                    /bin/kill -HUP "$PPID"
                fi
                [[ $SCENARIO != raced ]] ;;
            print-disabled)
                if [[ -e disabled ]]; then printf '\t"%s" => disabled\n' io.github.ddangjin.dooray-board; fi ;;
            enable|disable)
                [[ $2 == "gui/$(id -u)/io.github.ddangjin.dooray-board" ]] || exit 90
                if [[ $1 == enable ]]; then
                    rm -f "$sandbox/disabled"
                    if [[ $SCENARIO == install-plist-enable ]]; then
                        exchange_install_plist "$(<registered-path)" displaced-replacement.plist
                    fi
                else
                    touch disabled
                fi ;;
            bootstrap)
                [[ $2 == "gui/$(id -u)" && $3 == "$HOME/Library/LaunchAgents/"* ]] || exit 90
                if [[ $SCENARIO == concurrent ]]; then
                    if [[ $INSTALL_WRITER == first ]] && ! cmp -s "$3" original.plist; then
                        if [[ ! -e first-bootstrap ]]; then
                            touch first-bootstrap
                            printf 'published\n' >&7
                            read -r -t 5 release <&8
                            [[ $release == continue ]]
                        fi
                        exit 5
                    fi
                    [[ ! -e registered ]] || exit 5
                fi
                if [[ $SCENARIO == slow-bootout && -e registered ]]; then exit 5; fi
                case $SCENARIO in
                    install-plist-bootstrap-*)
                        if [[ ! -e install-exchanged ]]; then
                            touch install-exchanged
                            exchange_install_plist "$3" displaced-replacement.plist
                            case $SCENARIO in
                                install-plist-bootstrap-rejected) exit 5 ;;
                                install-plist-bootstrap-foreign-job)
                                    printf '%s\n' "$sandbox/foreign" > registered-program
                                    printf 'original\n' > registered
                                    exit 5 ;;
                                install-plist-bootstrap-signal)
                                    printf 'replacement\n' > registered
                                    [[ $PPID == "${FIXTURE_TARGET_PID:-}" ]] || exit 90
                                    /bin/kill -TERM "$PPID"
                                    exit 5 ;;
                            esac
                            printf 'replacement\n' > registered
                            exit 0
                        fi ;;
                    install-plist-rollback-bootstrap)
                        if ! cmp -s "$3" original.plist; then exit 5; fi
                        exchange_install_plist "$3" displaced.plist
                        printf '%s\n' "$sandbox/foreign" > registered-program
                        printf 'original\n' > registered
                        exit 0 ;;
                esac
                if cmp -s "$3" "$sandbox/original.plist"; then
                    printf 'original\n' > "$sandbox/registered"
                    runtime=$(plutil -extract ThrottleInterval raw -expect integer -o - "$3" 2>/dev/null) || runtime=10
                    printf '\tminimum runtime = %s\n' "$runtime" > registered-runtime
                    if directory=$(plutil -extract WorkingDirectory raw -expect string -o - "$3" 2>/dev/null); then
                        printf '%s\n' "$directory" > registered-directory
                    fi
                    case $SCENARIO in
                        bootstrap-registered-disabled) : > registered-properties ;;
                        bootstrap-arguments-*)
                            count=$(plutil -extract ProgramArguments raw -expect array -o - "$3")
                            for ((index=0; index<count; index++)); do
                                plutil -extract "ProgramArguments.$index" raw -expect string -o - "$3"
                            done > "$sandbox/registered-arguments" ;;
                        bootstrap-policy-*|bootstrap-schema-managed)
                            properties=
                            if [[ $(plutil -extract KeepAlive raw -expect bool -o - "$3" 2>/dev/null) == true ]]; then
                                properties=keepalive
                            elif [[ $(plutil -extract KeepAlive.SuccessfulExit raw -expect bool -o - "$3" 2>/dev/null) == false ]]; then
                                printf '\tsemaphores = {\n\t\tsuccessful exit => 0\n\t}\n' > registered-policy-evidence
                            fi
                            if [[ $(plutil -extract RunAtLoad raw -expect bool -o - "$3" 2>/dev/null) == true ]]; then
                                properties="${properties:+$properties | }runatload"
                            fi
                            if [[ $SCENARIO == bootstrap-schema-managed ]]; then
                                properties="${properties:+$properties | }inferred program"
                                if [[ $(plutil -extract ProcessType raw -expect string -o - "$3" 2>/dev/null) == Interactive ]]; then
                                    printf '%s\n' 'interactive (4)' > registered-spawn-type
                                fi
                            fi
                            printf '%s\n' "$properties" > registered-properties ;;
                    esac
                else
                    case $SCENARIO in
                        bootstrap-query) touch lookup-error; exit 5 ;;
                        rollback-registration-program) printf 'replacement\n' > registered; exit 5 ;;
                        bootstrap*|migrate-rollback|install-plist-rollback-target|install-plist-rollback-withdraw) exit 5 ;;
                        signal)
                            printf 'replacement\n' > "$sandbox/registered"
                            [[ $PPID == "${FIXTURE_TARGET_PID:-}" ]] || exit 90
                            /bin/kill -TERM "$PPID"
                            exit 5 ;;
                    esac
                    printf 'replacement\n' > "$sandbox/registered"
                fi ;;
            *) exit 0 ;;
        esac ;;
    pgrep) [[ $SCENARIO != query && ! -e lookup-error ]] || exit 2
        case $SCENARIO in
            stop-app-before-bootout|stop-metadata-before-bootout)
                exchange_stop_target
                exit 1 ;;
            stop-registration-path)
                printf '%s\n' "$HOME/Library/LaunchAgents/other.plist" > registered-path
                exit 1 ;;
            stop-registration-program)
                printf '%s\n' "$sandbox/foreign" > registered-program
                exit 1 ;;
            stop-registration-appeared)
                printf 'original\n' > registered
                exit 1 ;;
            stop-registration-disappeared)
                /bin/rm -f "$sandbox/registered"
                exit 1 ;;
            stop-registration-arguments)
                printf '%s\n' "$applications/DoorayBoard.app/Contents/MacOS/DoorayBoard" --quiet > registered-arguments
                exit 1 ;;
        esac
        if [[ ! -e registered ]]; then
            case $SCENARIO in
                query-after|uninstall-hup-query) exit 2 ;;
                signal-bootout-stuck|uninstall-hup-stuck) echo 99999999; exit 0 ;;
            esac
        fi
        case $SCENARIO in
            reuse-during-TERM|reuse-during-KILL)
                if [[ ! -e pid-reused ]]; then printf '%s\n' 99999998 99999999; else echo 99999999; fi ;;
            stop-managed-old-mapping) [[ -e registered ]] || exit 1; echo 99999999 ;;
            stuck|relative|alias|unrelated|spoofed|stop-app-before-TERM|stop-binary-before-TERM|stop-binary-before-KILL|stop-*-mapping*)
                echo 99999999 ;;
            *) exit 1 ;;
        esac ;;
    lsof)
        app_bin="$applications/DoorayBoard.app/Contents/MacOS/DoorayBoard"
        mapped=$app_bin
        name=$app_bin
        case $SCENARIO in
            reuse-during-TERM|reuse-during-KILL)
                if [[ $4 == 99999999 && -e pid-reused ]]; then mapped=other-agent; name=/other/DoorayBoard; fi ;;
            unrelated|spoofed) mapped=other-agent; name=/other/DoorayBoard ;;
            alias) name="$sandbox/absolute-alias" ;;
            stop-app-before-TERM|stop-binary-before-TERM|stop-binary-before-KILL)
                # Replace the item during the last PID inspection before the signal.
                trigger=2
                if [[ $SCENARIO == stop-binary-before-KILL ]]; then trigger=13; fi
                if [[ $(grep -c '^lsof ' events) == "$trigger" ]]; then exchange_stop_target; fi ;;
            stop-*-mapping*) mapped=previous-executable ;;
        esac
        printf 'p%s\nftxt\n' "$4"
        stat -f $'D0x%Xd\ni%i' "$mapped"
        if [[ ${!#} == -F*n* ]]; then printf 'n%s\n' "$name"; fi ;;
    ps) case $SCENARIO in
        unrelated) echo /other/DoorayBoard; exit ;;
        relative) echo ./DoorayBoard; exit ;;
        alias) echo "$sandbox/absolute-alias --display Demo"; exit ;;
        esac
        echo "$applications/DoorayBoard.app/Contents/MacOS/DoorayBoard --display Demo" ;;
    mv)
        for arg do case $arg in -*|"$applications"/*|"$HOME"/*) ;; *) exit 90 ;; esac; done
        exec /bin/mv "$@" ;;
    ruby)
        source=${@: -2:1}
        destination=${!#}
        for path in "$source" "$destination"; do
            case $path in "$applications"/*|"$HOME/Library/LaunchAgents/"*) ;; *) exit 90 ;; esac
        done
        if [[ $SCENARIO == uninstall-late-failure && $source == "$HOME/Library/LaunchAgents/"*.plist &&
              ! -e registered && ! -e $applications/DoorayBoard.app ]]; then exit 9; fi
        case $SCENARIO:$source:$destination in
            uninstall-app-exchange:"$applications/DoorayBoard.app":*/bundle)
                /bin/mv -h "$source" "$applications/displaced.app"
                /bin/mv -h "$applications/foreign.app" "$source"
                ;;
            install-plist-move:"$HOME/Library/LaunchAgents/"*.plist:*/previous.plist)
                exchange_install_plist "$source" displaced.plist
                ;;
            install-plist-publish:*/io.github.ddangjin.dooray-board.plist:"$HOME/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist"|\
            install-plist-rollback-target:*/previous.plist:"$HOME/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist")
                /bin/mv -h "$HOME/Library/LaunchAgents/foreign.plist" "$destination"
                ;;
            install-plist-rollback-withdraw:"$HOME/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist":*/withdrawn.plist)
                exchange_install_plist "$source" displaced-replacement.plist
                ;;
            uninstall-plist-exchange:"$HOME/Library/LaunchAgents/"*.plist:*/job.plist)
                /bin/mv -h "$source" "$HOME/Library/LaunchAgents/displaced.plist"
                /bin/mv -h "$HOME/Library/LaunchAgents/foreign.plist" "$source"
                ;;
            uninstall-app-reappears:"$HOME/Library/LaunchAgents/"*.plist:*/job.plist)
                /bin/mv -h "$applications/foreign.app" "$applications/DoorayBoard.app"
                ;;
        esac
        exec /usr/bin/ruby "$@" ;;
    rm) if [[ $SCENARIO == stageCleanup && $1 == -rf && $2 == "$HOME/Library/LaunchAgents/"*.plist.* ]]; then exit 9; fi
        for arg do case $arg in -*|"$sandbox"/*|"$HOME"/*) ;; *) exit 90 ;; esac; done
        case $SCENARIO:$2 in
            uninstall-late-failure:"$applications/DoorayBoard.app"|uninstall-cleanup-failure:"$applications/DoorayBoard.app.removing."*) exit 9 ;;
        esac
        exec /bin/rm "$@" ;;
    kill)
        case $SCENARIO in
            reuse-during-TERM|reuse-during-KILL)
                # Signaling the first app gives the second PID time to be reused.
                if [[ $1 == "-${SCENARIO##*-}" && $2 == 99999998 ]]; then touch pid-reused; fi ;;
        esac ;;
    sleep)
        if [[ -e unregistering ]]; then
            remaining=$(($(<unregistering) - 1))
            echo "$remaining" > unregistering
            if (( remaining == 0 )); then rm -f "$sandbox/registered" "$sandbox/unregistering"; fi
        fi ;;
    pkill) exit 0 ;;
esac
STUB
chmod +x bin/stub
for name in launchctl pgrep pkill ps lsof kill sleep mv rm ruby; do ln -s stub "bin/$name"; done
kill() { "$sandbox/bin/kill" "$@"; }
export -f kill
# Switch the synthetic job while rollback checks the app after observing the newly loaded job.
plutil() {
    if [[ $SCENARIO == rollback-registration-program && $1 == -extract && $2 == CFBundleIdentifier &&
          ${!#} == "$applications/DoorayBoard.app/Contents/Info.plist" &&
          -f $sandbox/registered && $(<"$sandbox/registered") == replacement ]]; then
        printf '%s\n' "$sandbox/foreign" > "$sandbox/registered-program"
        printf 'original\n' > "$sandbox/registered"
    fi
    /usr/bin/plutil "$@"
}
export -f plutil
cat > "$sandbox/uninstall-hup.bash" <<'SH'
# Run the actual HUP handler in the fixture shell after synthetic bootout,
# without sending a signal to any process. Do not load this in child shells.
unset BASH_ENV
launchctl() {
    "$sandbox/bin/launchctl" "$@" || return $?
    if [[ $1 == bootout ]]; then
        eval "set -- $(trap -p HUP)"
        [[ $# == 4 && $1 == trap && $2 == -- && $4 == SIGHUP ]] || exit 90
        eval "$3"
    fi
}
SH
label=io.github.ddangjin.dooray-board
plist="$HOME/Library/LaunchAgents/$label.plist"
app="$applications/DoorayBoard.app"
lock="$HOME/.$label.lock"
printf 'persistent lock\n' > "$lock"
touch "$sandbox/.DoorayBoard.app.old.other"
}
seed_launch_case() {
    # A prior fault injection must neither suppress this exchange nor supply its recovery copy.
    /bin/rm -f install-exchanged "${plist%/*}/displaced.plist" "${plist%/*}/displaced-replacement.plist"
    /bin/rm -rf foreign-stop.app displaced-stop.app
    /bin/rm -f stop-exchanged replacement-stop-executable displaced-stop-executable previous-executable registered-pid
    /bin/rm -rf "$app" "$plist".??????
    mkdir -p "$app/Contents/MacOS"
    printf 'synthetic executable\n' > "$app/Contents/MacOS/DoorayBoard"
    chmod +x "$app/Contents/MacOS/DoorayBoard"
    plutil -create xml1 "$app/Contents/Info.plist"
    plutil -insert CFBundleIdentifier -string "$label" "$app/Contents/Info.plist"
    plutil -create xml1 "$plist.new"
    plutil -insert Label -string "$label" "$plist.new"
    plutil -insert Program -string "$app/Contents/MacOS/DoorayBoard" "$plist.new"
    cp "$plist.new" original.plist
    /bin/mv "$plist.new" "$plist"
    printf 'original\n' > registered
    printf '%s\n' "$plist" > registered-path
    printf '%s\n' "$app/Contents/MacOS/DoorayBoard" > registered-program
    printf 'unrelated\n' > other-agent
    /bin/rm -f absolute-alias disabled lookup-error pid-reused registered-argument-zero registered-arguments \
        registered-policy-evidence registered-directory registered-spawn-type registered-environment unregistering
    : > registered-properties
    printf '\tminimum runtime = 10\n' > registered-runtime
    : > events
}
assert_launch_case() {
    local command=$1 expected=$3 result=0 script="$1.sh" keepalive=false runatload=false saved_runtime
    export SCENARIO=$2
    seed_launch_case
    case $SCENARIO in
        absent|bootstrap-unloaded|stop-registration-appeared) /bin/rm -f registered ;;
        uninstall-hup-unverified) printf '\tminimum runtime = 5\n' > registered-runtime ;;
        bootstrap-fresh) /bin/rm -f registered "$plist" ;;
        bootstrap-disabled) /bin/rm -f registered; touch disabled ;;
        bootstrap-registered-disabled) touch disabled ;;
        rollback-registration-program) touch disabled ;;
        bootstrap-arguments-*)
            live_display='Synthetic live display'
            disk_display=$live_display
            if [[ $SCENARIO == bootstrap-arguments-mismatch ]]; then disk_display='Synthetic disk display'; fi
            plutil -insert ProgramArguments -array "$plist"
            plutil -insert ProgramArguments.0 -string "$app/Contents/MacOS/DoorayBoard" "$plist"
            plutil -insert ProgramArguments.1 -string '--display' "$plist"
            plutil -insert ProgramArguments.2 -string "$disk_display" "$plist"
            cp "$plist" original.plist
            printf '%s\n' "$app/Contents/MacOS/DoorayBoard" '--display' "$live_display" > original-arguments
            cp original-arguments registered-arguments ;;
        bootstrap-policy-*)
            case $SCENARIO in
                bootstrap-policy-keepalive-off) printf 'keepalive | runatload\n' > registered-properties; runatload=true ;;
                bootstrap-policy-keepalive-on) printf 'runatload\n' > registered-properties; keepalive=true; runatload=true ;;
                bootstrap-policy-run-at-load-off) printf 'runatload\n' > registered-properties ;;
                bootstrap-policy-run-at-load-on) runatload=true ;;
                bootstrap-policy-match) printf 'keepalive | runatload\n' > registered-properties; keepalive=true; runatload=true ;;
                bootstrap-policy-missing) /bin/rm -f registered-properties ;;
                bootstrap-policy-recovery|bootstrap-policy-inverted)
                    runatload=true
                    printf 'runatload\n' > registered-properties
                    printf '\tsemaphores = {\n\t\tsuccessful exit => 0\n\t}\n' > registered-policy-evidence
                    if [[ $SCENARIO == bootstrap-policy-inverted ]]; then
                        printf '\tsemaphores = {\n\t\tsuccessful exit => 1\n\t}\n' > registered-policy-evidence
                    fi ;;
                bootstrap-policy-conditional-live)
                    printf 'runatload\n' > registered-properties
                    printf '\tsemaphores = {\n\t\tsuccessful exit => 1\n\t}\n' > registered-policy-evidence
                    runatload=true ;;
                bootstrap-policy-pathstate-live)
                    printf '\tevent triggers = {\n\t\tcom.apple.launchd.PathState => {\n\t\t\tkeepalive = 1\n\t\t\tstream = com.apple.fsevents.matching\n\t\t}\n\t}\n' > registered-policy-evidence ;;
            esac
            if [[ $SCENARIO == bootstrap-policy-recovery || $SCENARIO == bootstrap-policy-inverted ]]; then
                plutil -insert KeepAlive -dictionary "$plist"
                plutil -insert KeepAlive.SuccessfulExit -bool NO "$plist"
            elif [[ $SCENARIO == bootstrap-policy-conditional-saved ]]; then
                plutil -insert KeepAlive -dictionary "$plist"
                plutil -insert KeepAlive.Crashed -bool YES "$plist"
            else
                plutil -insert KeepAlive -bool "$keepalive" "$plist"
            fi
            plutil -insert RunAtLoad -bool "$runatload" "$plist"
            cp "$plist" original.plist ;;
        bootstrap-schema-*|migrate-*)
            case $SCENARIO in
                bootstrap-schema-directory-edited|bootstrap-schema-directory-removed)
                    printf '%s\n' "$sandbox/old working directory" > registered-directory
                    if [[ $SCENARIO == bootstrap-schema-directory-edited ]]; then
                        plutil -insert WorkingDirectory -string "$sandbox/new working directory" "$plist"
                    fi ;;
                bootstrap-schema-custom-key) plutil -insert Umask -integer 63 "$plist" ;;
                bootstrap-schema-process-edited|bootstrap-schema-managed*|migrate-*)
                    plutil -remove Program "$plist"
                    plutil -insert ProgramArguments -array "$plist"
                    plutil -insert ProgramArguments.0 -string "$app/Contents/MacOS/DoorayBoard" "$plist"
                    plutil -insert RunAtLoad -bool YES "$plist"
                    plutil -insert KeepAlive -bool YES "$plist"
                    plutil -insert ThrottleInterval -integer 5 "$plist"
                    plutil -insert ProcessType -string Interactive "$plist"
                    plutil -insert LimitLoadToSessionType -string Aqua "$plist"
                    if [[ $SCENARIO == bootstrap-schema-process-edited ]]; then
                        printf '%s\n' 'background (1)' > registered-spawn-type
                    else
                        printf '%s\n' 'interactive (4)' > registered-spawn-type
                    fi
                    printf 'keepalive | runatload | inferred program\n' > registered-properties
                    printf '\tminimum runtime = 5\n' > registered-runtime
                    case $SCENARIO in
                        migrate-*)
                            mkdir -p "$HOME/Library/Caches"
                            printf '99999999\n' > registered-pid
                            case $SCENARIO in
                                migrate-custom)
                                    plutil -replace ThrottleInterval -integer 30 "$plist"
                                    printf '\tminimum runtime = 30\n' > registered-runtime ;;
                                migrate-alias)
                                    ln -s "$app/Contents/MacOS/DoorayBoard" "$sandbox/absolute-alias"
                                    printf '%s\n' "$sandbox/absolute-alias" > registered-program
                                    printf '%s\n' "$app/Contents/MacOS/DoorayBoard" > registered-arguments ;;
                                migrate-other) printf '99999998\n' > registered-pid ;;
                                migrate-disabled) touch disabled ;;
                                migrate-unloaded) /bin/rm -f registered ;;
                            esac ;;
                        bootstrap-schema-managed-environment)
                            printf '\t\tFIXTURE_JOB_SETTING => synthetic custom environment\n' > registered-environment ;;
                        bootstrap-schema-managed-path)
                            printf '\t\tPATH => /synthetic/bin\n' > registered-environment ;;
                    esac ;;
            esac
            cp "$plist" original.plist ;;
        bootstrap-throttle-*)
            printf 'keepalive | runatload\n' > registered-properties
            plutil -insert KeepAlive -bool YES "$plist"
            plutil -insert RunAtLoad -bool YES "$plist"
            saved_runtime=5
            case $SCENARIO in
                bootstrap-throttle-edited|bootstrap-throttle-conflicting-evidence) saved_runtime=60 ;;
                bootstrap-throttle-removed) saved_runtime= ;;
                bootstrap-throttle-invalid-type)
                    plutil -insert ThrottleInterval -string 5 "$plist"
                    saved_runtime= ;;
            esac
            if [[ -n $saved_runtime ]]; then plutil -insert ThrottleInterval -integer "$saved_runtime" "$plist"; fi
            printf '\tminimum runtime = 5\n' > registered-runtime
            case $SCENARIO in
                bootstrap-throttle-missing)
                    printf '\tenvironment = {\n\t\tminimum runtime = 5\n\t}\n' > registered-runtime ;;
                bootstrap-throttle-ambiguous) printf '\tminimum runtime = 10\n' >> registered-runtime ;;
                bootstrap-throttle-conflicting-evidence)
                    printf '\tminimum runtime = 60\n\tbase minimum runtime = 5\n' > registered-runtime ;;
            esac
            cp registered-runtime original-runtime
            cp "$plist" original.plist ;;
        alias) ln -s "$app/Contents/MacOS/DoorayBoard" absolute-alias ;;
        other-registration) printf '%s\n' "$HOME/Library/LaunchAgents/other.plist" > registered-path ;;
        other-registered-program)
            printf '%s\n' "$sandbox/foreign" > registered-program
            printf '%s\n' "$app/Contents/MacOS/DoorayBoard" > registered-argument-zero ;;
        other-registered-arguments)
            /bin/rm -f registered-program
            printf '%s\n' "$sandbox/foreign" > registered-argument-zero ;;
        owned-registered-arguments|owned-registered-program)
            argument_zero="$app/Contents/MacOS/DoorayBoard"
            if [[ $SCENARIO == owned-registered-arguments ]]; then
                /bin/rm -f registered-program
                plutil -remove Program "$plist"
            else
                ln -s "$app/Contents/MacOS/DoorayBoard" absolute-alias
                printf '%s\n' "$sandbox/absolute-alias" > registered-program
                argument_zero="$sandbox/foreign"
            fi
            plutil -insert ProgramArguments -array "$plist"
            plutil -insert ProgramArguments.0 -string "$argument_zero" "$plist"
            plutil -insert ProgramArguments.1 -string '--display' "$plist"
            plutil -insert ProgramArguments.2 -string 'Synthetic display' "$plist"
            cp "$plist" original.plist
            printf '%s\n' "$argument_zero" '--display' 'Synthetic display' > registered-arguments ;;
        missing) /bin/rm -rf "$app" ;;
        stop-app-before-*|stop-metadata-before-bootout)
            cp -R "$app" foreign-stop.app
            plutil -replace CFBundleIdentifier -string other foreign-stop.app/Contents/Info.plist
            if [[ $SCENARIO == *-TERM ]]; then /bin/rm -f registered; fi ;;
        stop-binary-before-*)
            cp -p "$app/Contents/MacOS/DoorayBoard" replacement-stop-executable
            /bin/rm -f registered ;;
        stop-*-mapping*)
            # The process keeps the original inode mapped while the pathname names the replacement.
            /bin/mv "$app/Contents/MacOS/DoorayBoard" previous-executable
            printf 'replacement executable\n' > "$app/Contents/MacOS/DoorayBoard"
            chmod +x "$app/Contents/MacOS/DoorayBoard"
            case $SCENARIO in
                stop-stale-mapping) /bin/rm -f registered ;;
                stop-managed-old-mapping*) echo 99999999 > registered-pid ;;
                stop-other-job-mapping) echo 99999998 > registered-pid ;;
            esac ;;
        uninstall-app-exchange|uninstall-app-reappears)
            foreign_app="$applications/foreign.app"
            cp -R "$app" "$foreign_app"
            plutil -replace CFBundleIdentifier -string other "$foreign_app/Contents/Info.plist"
            printf 'foreign executable\n' > "$foreign_app/Contents/MacOS/DoorayBoard" ;;
        uninstall-plist-exchange|install-plist-*)
            foreign_plist="$HOME/Library/LaunchAgents/foreign.plist"
            cp "$plist" "$foreign_plist"
            if [[ $SCENARIO != install-plist-same-bytes ]]; then
                plutil -replace Program -string "$sandbox/foreign" "$foreign_plist"
            fi
            cp "$foreign_plist" original-foreign.plist
            foreign_identity=$(stat -f '%d:%i' "$foreign_plist")
            if [[ $SCENARIO == install-plist-bootstrap-* || $SCENARIO == install-plist-in-place ||
                $SCENARIO == install-plist-enable ]]; then
                touch disabled
            fi ;;
        foreign|foreign-bundle-newline|linked-metadata)
            local info="$app/Contents/Info.plist"
            case $SCENARIO in
                foreign) plutil -replace CFBundleIdentifier -string other "$info" ;;
                foreign-bundle-newline) plutil -replace CFBundleIdentifier -string "$label"$'\n' "$info" ;;
                linked-metadata) /bin/mv "$info" linked-info.plist; ln -s "$sandbox/linked-info.plist" "$info" ;;
            esac
            cp -L "$info" original-info.plist ;;
        foreign-label|foreign-plist|foreign-program-with-args|foreign-plist-missing|bad-program|bad-program-arguments|owned-arguments|owned-program-precedence)
            /bin/rm -f registered
            case $SCENARIO in
                foreign-label) plutil -replace Label -string other "$plist" ;;
                foreign-plist|foreign-program-with-args|foreign-plist-missing) plutil -replace Program -string "$sandbox/foreign" "$plist" ;;
                bad-program) plutil -replace Program -integer 1 "$plist" ;;
                bad-program-arguments) plutil -insert ProgramArguments -array "$plist"; plutil -insert ProgramArguments.0 -integer 1 "$plist" ;;
                owned-arguments) plutil -remove Program "$plist" ;;
            esac
            case $SCENARIO in
                foreign-program-with-args|bad-program|owned-arguments|owned-program-precedence)
                    plutil -insert ProgramArguments -array "$plist"
                    if [[ $SCENARIO == owned-program-precedence ]]; then
                        plutil -insert ProgramArguments.0 -string "$sandbox/foreign" "$plist"
                    else
                        plutil -insert ProgramArguments.0 -string "$app/Contents/MacOS/DoorayBoard" "$plist"
                    fi
                    plutil -insert ProgramArguments.1 -string '--quiet' "$plist" ;;
                foreign-plist-missing) /bin/rm -rf "$app" ;;
            esac
            cp "$plist" original.plist ;;
        empty) : > "$app/Contents/MacOS/DoorayBoard" ;;
        checkout-newline)
            local checkout=$'script checkout\n'
            mkdir -p "$checkout" "search/$checkout"
            cp "$script" launchagent-common.sh lifecycle-paths.sh "$checkout/"
            script="$checkout/$script" ;;
        link) /bin/mv "$app" "$sandbox/target-$command"; ln -s "$sandbox/target-$command" "$app" ;;
    esac
    if [[ $SCENARIO == migrate-* ]]; then
        CDPATH="$sandbox/search" /bin/bash "$script" --migrate 99999999 > output 2>&1 || result=$?
        if [[ $SCENARIO == migrate-rollback || $SCENARIO == migrate-lookup ]]; then
            cmp -s "$plist" original.plist && [[ $(<registered) == original ]] &&
                grep -q '^launchctl bootout ' events && grep -q '^launchctl bootstrap ' events ||
                { cat output events >&2; exit 1; }
        elif [[ $SCENARIO != migrate-managed ]]; then
            if ! cmp -s "$plist" original.plist || grep -Eq '^launchctl (bootout|bootstrap|enable|disable) |^p?kill ' events; then
                echo "$SCENARIO: automatic migration changed a non-target job" >&2
                exit 1
            fi
            echo "PASS $command $SCENARIO"
            return
        fi
    elif [[ $SCENARIO == uninstall-hup* ]]; then
        CDPATH="$sandbox/search" BASH_ENV="$sandbox/uninstall-hup.bash" /bin/bash "$script" > output 2>&1 || result=$?
    else
        # An embedded shell may give a real child the host application's PID as PPID.
        if [[ $SCENARIO == uninstall-unwritable ]]; then chmod a-w "$applications"; fi
        CDPATH="$sandbox/search" /bin/bash -c 'export FIXTURE_TARGET_PID=$$; exec /bin/bash "$@"' fixture "$script" > output 2>&1 || result=$?
        if [[ $SCENARIO == uninstall-unwritable ]]; then chmod u+w "$applications"; fi
    fi
    if [[ $result != "$expected" ]]; then echo "$command $2: expected $expected, got $result"; cat output events; exit 1; fi
    [[ -f $lock && $(<"$lock") == 'persistent lock' &&
        -f $sandbox/.DoorayBoard.app.old.other && $(<other-agent) == unrelated ]] ||
        { echo "$command $2: unrelated state changed" >&2; exit 1; }
    if [[ $result != 0 ]]; then
        ! grep -Eq 'Installed and (started|registered)|Removed LaunchAgent' output || exit 1
        case $SCENARIO in
            stop-registration-*)
                if ! cmp -s "$plist" original.plist || [[ ! -f $app/Contents/MacOS/DoorayBoard ||
                   $(<"$app/Contents/MacOS/DoorayBoard") != 'synthetic executable' ]] ||
                   grep -Eq '^launchctl (bootout|bootstrap|enable|disable) |^p?kill ' events; then
                    echo "$SCENARIO: expected the intervening registration, app, and plist to remain untouched" >&2
                    cat output events >&2
                    exit 1
                fi
                if [[ $SCENARIO == stop-registration-disappeared ]]; then
                    [[ ! -e registered ]] || exit 1
                else
                    [[ -f registered && $(<registered) == original ]] || exit 1
                fi
                case $SCENARIO in
                    stop-registration-path) [[ $(<registered-path) == "$HOME/Library/LaunchAgents/other.plist" ]] || exit 1 ;;
                    stop-registration-program) [[ $(<registered-program) == "$sandbox/foreign" ]] || exit 1 ;;
                    stop-registration-arguments) grep -Fxq -- --quiet registered-arguments || exit 1 ;;
                esac ;;
            rollback-registration-program)
                if ! cmp -s "$plist" original.plist || [[ $(<registered) != original ||
                   $(<registered-program) != "$sandbox/foreign" || -e disabled ]] ||
                   [[ $(awk '$1 == "launchctl" && $2 !~ /^(print|print-disabled)$/ { print $2 }
                            $1 ~ /^(kill|pkill)$/ { print $1 }' events) != $'bootout\nenable\nbootstrap' ]] ||
                   ! grep -Fq 'Recovery files retained' output; then
                    echo "$SCENARIO: expected rollback to preserve the intervening job and report the retained files" >&2
                    cat output events >&2
                    exit 1
                fi ;;
            uninstall-unwritable|uninstall-late-failure)
                if ! cmp -s "$plist" original.plist || [[ ! -f registered || $(<registered) != original ||
                       ! -f $app/Contents/MacOS/DoorayBoard ||
                       $(<"$app/Contents/MacOS/DoorayBoard") != 'synthetic executable' ]]; then
                    echo "$SCENARIO: failed removal did not preserve the previous app, plist, and registration" >&2
                    cat output events >&2
                    exit 1
                fi
                if [[ $SCENARIO == uninstall-unwritable ]]; then
                    if grep -Eq '^launchctl (bootout|bootstrap|enable|disable) |^p?kill ' events; then
                        echo "$SCENARIO: removal modified the job despite a preflight filesystem failure" >&2
                        cat output events >&2
                        exit 1
                    fi
                elif ! grep -q '^launchctl bootout ' events || ! grep -q '^launchctl bootstrap ' events; then
                    echo "$SCENARIO: expected restoration after stopping the registered job" >&2
                    cat output events >&2
                    exit 1
                fi ;;
            uninstall-app-exchange|uninstall-app-reappears|uninstall-plist-exchange)
                if [[ -e registered ]] || grep -q '^launchctl bootstrap ' events; then
                    echo "$SCENARIO: must not register a job after losing ownership" >&2
                    exit 1
                fi
                case $SCENARIO in
                    uninstall-app-exchange)
                        backups=("$applications/displaced.app")
                        cmp -s "$plist" original.plist || exit 1 ;;
                    uninstall-app-reappears)
                        backups=("$app".removing.*/bundle)
                        cmp -s "$plist" original.plist &&
                            grep -Fq "${backups[0]%/*}" output || exit 1 ;;
                    uninstall-plist-exchange)
                        backups=("$app")
                        cmp -s "$plist" original-foreign.plist &&
                            cmp -s "$HOME/Library/LaunchAgents/displaced.plist" original.plist || exit 1 ;;
                esac
                if [[ $SCENARIO != uninstall-plist-exchange ]]; then
                    [[ -f $app/Contents/MacOS/DoorayBoard &&
                        $(<"$app/Contents/MacOS/DoorayBoard") == 'foreign executable' ]] || exit 1
                fi
                [[ -f ${backups[0]}/Contents/MacOS/DoorayBoard &&
                    $(<"${backups[0]}/Contents/MacOS/DoorayBoard") == 'synthetic executable' ]] || exit 1 ;;
            uninstall-hup*)
                if ! cmp -s "$plist" original.plist || [[ ! -f $app/Contents/MacOS/DoorayBoard ||
                   $(<"$app/Contents/MacOS/DoorayBoard") != 'synthetic executable' ]] ||
                   ! grep -q '^launchctl bootout ' events || grep -Eq '^p?kill ' events; then
                    echo "$SCENARIO: expected interrupted bootout with intact files and no process signals" >&2
                    cat output events >&2
                    exit 1
                fi
                if [[ $SCENARIO == uninstall-hup ]]; then
                    if [[ ! -f registered || $(<registered) != original || $(grep -c '^launchctl bootstrap ' events) != 1 ]]; then
                        echo "$SCENARIO: expected exactly one restoration of the previous registration" >&2
                        cat output events >&2
                        exit 1
                    fi
                elif [[ -e registered ]] || grep -q '^launchctl bootstrap ' events ||
                     ! grep -Fq 'was not re-registered' output; then
                    echo "$SCENARIO: expected no restart and an explanation when safe rollback could not be verified" >&2
                    cat output events >&2
                    exit 1
                fi ;;
            install-plist-*)
                if ! cmp -s "$plist" original-foreign.plist; then
                    echo "$SCENARIO: intervening plist was not preserved" >&2
                    cat output events >&2
                    exit 1
                fi
                if [[ $SCENARIO != install-plist-in-place && $(stat -f '%d:%i' "$plist") != "$foreign_identity" ]]; then
                    echo "$SCENARIO: intervening plist inode changed" >&2
                    exit 1
                fi
                if [[ $SCENARIO == install-plist-bootstrap-foreign-job || $SCENARIO == install-plist-rollback-bootstrap ]]; then
                    [[ -e registered && $(<registered-program) == "$sandbox/foreign" ]] || exit 1
                    [[ $(grep -c '^launchctl bootout ' events) == 1 ]] || exit 1
                else
                    [[ ! -e registered ]] || exit 1
                fi
                case $SCENARIO in
                    install-plist-bootstrap-foreign-job)
                        if [[ -e disabled ||
                              $(awk '$1 == "launchctl" && $2 !~ /^(print|print-disabled)$/ { print $2 }
                                     $1 ~ /^(kill|pkill)$/ { print $1 }' events) != $'bootout\nenable\nbootstrap' ]] ||
                           ! grep -Fq "Refusing to modify gui/$(id -u)/$label: expected a loaded program" output ||
                           ! grep -Fq 'Recovery files retained' output; then
                            echo "$SCENARIO: expected refusal and recovery guidance without mutating the intervening job" >&2
                            cat output events >&2
                            exit 1
                        fi ;;
                    install-plist-bootstrap-*)
                        [[ $(grep -c '^launchctl bootstrap ' events) == 1 &&
                           $(grep -c '^launchctl disable ' events) == 1 && -f disabled ]] || exit 1 ;;
                    install-plist-enable)
                        ! grep -q '^launchctl bootstrap ' events && [[ -f disabled ]] || exit 1 ;;
                    install-plist-rollback-*) ;;
                    *)
                        ! grep -Eq '^launchctl (bootstrap|enable|disable) ' events || exit 1
                        if [[ $SCENARIO == install-plist-in-place ]]; then [[ -f disabled ]] || exit 1; fi ;;
                esac
                local preserved=no candidate
                for candidate in "${plist%/*}/displaced.plist" "$plist".*/{previous.plist,verified.plist}; do
                    if cmp -s "$candidate" original.plist; then
                        preserved=yes
                        case $candidate in "$plist".*/*) grep -Fq "${candidate%/*}" output || exit 1 ;; esac
                        break
                    fi
                done
                [[ $preserved == yes ]] || exit 1 ;;
            bootstrap|signal|signal-bootout|migrate-rollback|migrate-lookup) cmp "$plist" original.plist && [[ $(<registered) == original ]] || exit 1 ;;
            bootstrap-arguments-*)
                if ! cmp -s "$plist" original.plist || [[ ! -f $app/Contents/MacOS/DoorayBoard || ! -f registered ]] ||
                   ! cmp -s registered-arguments original-arguments; then
                    echo "$SCENARIO: previous live arguments were not preserved" >&2
                    exit 1
                fi
                if [[ $SCENARIO == bootstrap-arguments-mismatch ]]; then
                    if grep -Eq '^launchctl (bootout|bootstrap|enable|disable) |^p?kill ' events ||
                       ! grep -Fq 'Cannot verify the previous LaunchAgent arguments' output ||
                       grep -Fq -e "$live_display" -e "$disk_display" output; then
                        echo "$SCENARIO: expected refusal before mutation without printing arguments" >&2
                        exit 1
                    fi
                elif ! grep -q '^launchctl bootout ' events || ! grep -q '^launchctl bootstrap ' events; then
                    echo "$SCENARIO: expected the matching prior job to be restored after bootstrap failure" >&2
                    exit 1
                fi ;;
            bootstrap-schema-*)
                if ! cmp -s "$plist" original.plist || [[ $(<registered) != original ]] ||
                   { [[ $SCENARIO == bootstrap-schema-directory-* ]] &&
                     [[ ! -f registered-directory || $(<registered-directory) != "$sandbox/old working directory" ]]; }; then
                    echo "$SCENARIO: previous plist or live registration changed" >&2
                    cat output events >&2
                    exit 1
                fi
                if [[ $SCENARIO == bootstrap-schema-managed ]]; then
                    if ! grep -q '^launchctl bootout ' events || ! grep -q '^launchctl bootstrap ' events ||
                       ! grep -Fq 'Could not register' output ||
                       [[ ! -f registered-spawn-type || $(<registered-spawn-type) != 'interactive (4)' ||
                          $(<registered-properties) != 'keepalive | runatload | inferred program' ||
                          $(<registered-runtime) != $'\tminimum runtime = 5' ]]; then
                        echo "$SCENARIO: expected failed replacement and rollback of the managed job" >&2
                        cat output events >&2
                        exit 1
                    fi
                elif grep -Eq '^(launchctl (bootout|bootstrap|enable|disable) |p?kill )' events ||
                     ! grep -Fq 'Cannot verify the previous LaunchAgent configuration' output ||
                     grep -Fq -e "$sandbox/old working directory" -e "$sandbox/new working directory" \
                         -e FIXTURE_JOB_SETTING -e 'synthetic custom environment' -e /synthetic/bin output; then
                    echo "$SCENARIO: expected refusal before mutation without printing custom settings" >&2
                    cat output events >&2
                    exit 1
                fi
                if [[ $SCENARIO == bootstrap-schema-managed-* && ! -f registered-environment ]]; then
                    echo "$SCENARIO: previous job environment was lost" >&2
                    exit 1
                fi ;;
            bootstrap-throttle-*)
                if ! cmp -s "$plist" original.plist || [[ $(<registered) != original ]] ||
                   ! cmp -s registered-runtime original-runtime; then
                    echo "$SCENARIO: previous registration's restart throttle was not preserved" >&2
                    if [[ -f registered-runtime ]]; then cat registered-runtime >&2; fi
                    cat output events >&2
                    exit 1
                fi
                if [[ $SCENARIO == bootstrap-throttle-match ]]; then
                    if ! grep -q '^launchctl bootout ' events || ! grep -q '^launchctl bootstrap ' events ||
                       ! grep -Fq 'Could not register' output; then
                        echo "$SCENARIO: expected failed replacement and rollback of the matching prior job" >&2
                        cat output events >&2
                        exit 1
                    fi
                elif grep -Eq '^(launchctl (bootout|bootstrap|enable|disable) |p?kill )' events ||
                     ! grep -Fq 'Cannot verify the previous LaunchAgent restart throttle' output; then
                    echo "$SCENARIO: expected refusal before mutating the prior job" >&2
                    cat output events >&2
                    exit 1
                fi ;;
            bootstrap-policy-recovery)
                cmp "$plist" original.plist && [[ $(<registered) == original && $(<registered-properties) == runatload ]] &&
                    grep -q '^launchctl bootout ' events && grep -q '^launchctl bootstrap ' events &&
                    grep -q 'successful exit => 0' registered-policy-evidence ||
                    { echo "Failed to restore crash recovery policy" >&2; cat output events >&2; exit 1; } ;;
            bootstrap-policy-match)
                if ! cmp -s "$plist" original.plist || [[ $(<registered) != original ||
                   $(<registered-properties) != 'keepalive | runatload' ]] ||
                   ! grep -q '^launchctl bootout ' events || ! grep -q '^launchctl bootstrap ' events; then
                    echo "$SCENARIO: expected the matching prior startup policy to be restored" >&2
                    cat output events >&2
                    exit 1
                fi ;;
            bootstrap-policy-*)
                if ! cmp -s "$plist" original.plist || [[ $(<registered) != original ]] ||
                   grep -Eq '^(launchctl (bootout|bootstrap|enable|disable) |p?kill )' events ||
                   ! grep -Fq 'Cannot verify the previous LaunchAgent startup policy' output; then
                    echo "$SCENARIO: expected refusal before changing the installed startup policy" >&2
                    cat output events >&2
                    exit 1
                fi ;;
            bootstrap-disabled|bootstrap-registered-disabled)
                if ! cmp -s "$plist" original.plist || [[ ! -e disabled ]] ||
                   [[ $(grep -c '^launchctl disable ' events) != 1 ]]; then
                    echo "$SCENARIO: expected the original plist and disabled policy to be restored" >&2
                    cat output events >&2
                    exit 1
                fi
                if [[ $SCENARIO == bootstrap-disabled ]]; then
                    [[ ! -e registered ]] || exit 1
                else
                    [[ -e registered && $(<registered) == original ]] || exit 1
                fi ;;
            bootstrap-unloaded) cmp "$plist" original.plist && [[ ! -e registered ]] || exit 1 ;;
            bootstrap-query|signal-bootout-stuck)
                if ! cmp -s "$plist" original.plist || [[ -e registered ]] || ! grep -q 'Recovery files retained' output; then
                    printf '%s: expected the previous plist preserved without re-registering the job\n' "$SCENARIO" >&2
                    cat output events >&2
                    exit 1
                fi ;;
            bootstrap-fresh) [[ ! -e $plist && ! -e registered ]] || exit 1 ;;
            foreign-plist-missing) cmp "$plist" original.plist && [[ ! -e $app && ! -e registered ]] || exit 1 ;;
            foreign|foreign-bundle-newline|linked-metadata)
                if [[ -s events || $(<registered) != original ||
                      $(<"$app/Contents/MacOS/DoorayBoard") != 'synthetic executable' ||
                      ( $SCENARIO == linked-metadata && ! -L $info ) ]] ||
                   ! cmp -s "$plist" original.plist || ! cmp -s "$info" original-info.plist ||
                   ! grep -Fq 'Refusing to modify a link or unrelated bundle' output; then
                    echo "$command $SCENARIO: expected refusal without changing the bundle, plist, or registration" >&2
                    cat output events >&2
                    exit 1
                fi ;;
            other-registered-program|other-registered-arguments)
                if ! cmp -s "$plist" original.plist || [[ $(<registered) != original ]] ||
                   [[ $(<"$app/Contents/MacOS/DoorayBoard") != 'synthetic executable' ]] ||
                   grep -Eq '^(launchctl (bootout|bootstrap|enable|disable) |p?kill )' events; then
                    printf '%s %s: foreign job or installed files changed\n' "$command" "$SCENARIO" >&2
                    cat output events >&2
                    exit 1
                fi ;;
            stop-*-mapping*)
                if ! cmp -s "$plist" original.plist ||
                   [[ $(<"$app/Contents/MacOS/DoorayBoard") != 'replacement executable' ]] ||
                   ! grep -Fq 'Quit the previous DoorayBoard instance' output ||
                   ! grep -Fq "rerun $command.sh" output ||
                   grep -Eq '^(launchctl (bootstrap|enable|disable) |p?kill )' events; then
                    echo "$command $SCENARIO: expected preservation and quit guidance without sending a signal" >&2
                    cat output events >&2
                    exit 1
                fi
                case $SCENARIO in
                    stop-managed-old-mapping-lingers)
                        [[ ! -e registered ]] && grep -q '^launchctl bootout ' events || exit 1 ;;
                    *)
                        ! grep -q '^launchctl bootout ' events || exit 1
                        if [[ $SCENARIO == stop-other-job-mapping ]]; then
                            [[ $(<registered) == original ]] || exit 1
                        fi ;;
                esac ;;
            stop-*-before-*)
                local expected_signals=
                if [[ $SCENARIO == stop-binary-before-KILL ]]; then expected_signals='kill -TERM 99999999'; fi
                if ! cmp -s "$plist" original.plist || [[ ! -f stop-exchanged || ! -d $app ]] ||
                   ! grep -Fq 'changed during' output ||
                   grep -Eq '^launchctl (bootout|bootstrap|enable|disable) |^pkill ' events ||
                   [[ $(grep -E '^kill ' events || :) != "$expected_signals" ]]; then
                    printf '%s %s: expected refusal before affecting the replacement\n' "$command" "$SCENARIO" >&2
                    cat output events >&2
                    exit 1
                fi
                if [[ $SCENARIO == *-bootout && $(<registered) != original ]]; then exit 1; fi ;;
            *) cmp "$plist" original.plist && [[ -d $app ]] || exit 1
                ! grep -q '^launchctl bootstrap' events || exit 1 ;;
        esac
    elif [[ $command == uninstall ]]; then
        [[ ! -e $app && ! -e $plist && ! -e registered ]] ||
            { echo "$command $2: installed files remain" >&2; exit 1; }
        grep -Fq 'ServiceManagement login items were not changed.' output ||
            { echo "$command $2: missing login-item removal guidance" >&2; exit 1; }
    else
        plutil -lint "$plist" >/dev/null
        grep -q 'launchctl bootstrap' events
        grep -q 'Installed and registered LaunchAgent' output
        if [[ $(plutil -extract RunAtLoad raw -expect bool -o - "$plist") != true ||
              $(plutil -extract KeepAlive raw -expect dictionary -o - "$plist") != SuccessfulExit ||
              $(plutil -extract KeepAlive.SuccessfulExit raw -expect bool -o - "$plist") != false ]]; then
            echo "$SCENARIO: expected login startup and recovery only after unsuccessful exit" >&2
            exit 1
        fi
        ! grep -q 'started LaunchAgent' output || exit 1
    fi
    case $SCENARIO in
        unrelated|spoofed) ! grep -Eq '^(p?kill) ' events || exit 1 ;;
        stop-managed-old-mapping)
            grep -q '^launchctl bootout ' events && ! grep -Eq '^(p?kill) ' events || exit 1 ;;
        reuse-during-TERM|reuse-during-KILL)
            local expected_signals='kill -TERM 99999998'
            if [[ $SCENARIO == reuse-during-KILL ]]; then
                expected_signals+=$'\nkill -TERM 99999999\nkill -KILL 99999998'
            fi
            if [[ $(grep '^kill ' events) != "$expected_signals" ]]; then
                printf '%s %s: expected signals only to verified apps; observed:\n' "$command" "$SCENARIO" >&2
                grep '^kill ' events >&2
                exit 1
            fi ;;
        stuck|alias) grep -q 'kill -KILL 99999999' events ;;
        foreign-label|foreign-plist|foreign-program-with-args|foreign-plist-missing|bad-program|bad-program-arguments|empty|other-registration|query)
            if grep -q '^launchctl bootout' events; then
                printf '%s %s: bootout occurred before preflight passed\n' "$command" "$SCENARIO" >&2
                cat events >&2
                exit 1
            fi ;;
    esac
    case $SCENARIO in
        uninstall-cleanup-failure)
            local -a retained=("$applications"/DoorayBoard.app.removing.*/bundle/Contents/MacOS/DoorayBoard)
            if [[ ${#retained[@]} != 1 || ! -f ${retained[0]} ]] ||
               ! grep -Fq "Warning: Could not remove uninstall staging files at ${retained[0]%/bundle/*}" output; then
                echo "$SCENARIO: expected a warning naming the remaining staged bundle" >&2
                cat output events >&2
                exit 1
            fi
            # Do not let a later rollback case mistake this deliberate leftover for its own backup.
            /bin/rm -rf "${retained[0]%/bundle/*}" ;;
        query)
            if [[ $(<registered) != original ]] || ! grep -Fq 'No registration changes were made' output; then
                printf '%s %s: expected preflight failure guidance and original registration\n' "$command" "$SCENARIO" >&2
                cat output events >&2
                exit 1
            fi ;;
        query-after|stuck)
            if [[ -e registered ]] || ! grep -q '^launchctl bootout' events ||
               ! grep -Fq 'The LaunchAgent remains unregistered' output ||
               ! grep -Fq "rerun $command.sh" output; then
                printf '%s %s: expected retry guidance without re-registering\n' "$command" "$SCENARIO" >&2
                cat output events >&2
                exit 1
            fi ;;
        stageCleanup)
            if [[ $(<registered) != replacement ]] || ! grep -Eq '^Warning:.*LaunchAgents/.+\.plist\.' output; then
                printf '%s %s: expected successful registration and a cleanup warning with its path\n' "$command" "$SCENARIO" >&2
                cat output events >&2
                exit 1
            fi ;;
    esac
    echo "PASS $command $2"
}

fixture_count=0 fixture_next=0 fixture_status=0
remove_fixture() {
    local dir="$1/launch/applications"
    # Cancellation can interrupt uninstall-unwritable before it restores this mode.
    if [[ -d $dir && ! -w $dir ]]; then chmod u+w "$dir"; fi
    /bin/rm -rf "$1"
}
cleanup_fixture_workers() {
    local pid root workers
    jobs -p > "$tmp/worker-pids"
    workers=$(<"$tmp/worker-pids")
    # Stop entire monitored job groups, including blocked fixture descendants.
    for pid in $workers; do /bin/kill -KILL -- "-$pid" 2>/dev/null || :; done
    for pid in $workers; do wait "$pid" 2>/dev/null || :; done
    for root in "$tmp"/fixture-*/; do
        if [[ -d $root ]]; then remove_fixture "$root"; fi
    done
    /bin/rm -rf "$tmp"
}
wait_fixture() {
    local index pid running status=0 log
    # Bash 3.2 has no wait -n. Workers report completion out of order so a
    # slow group doesn't hold a slot open. Check the job table if a signal
    # killed a worker before it could write its completion record.
    while :; do
        if read -r -t 1 index <&9; then
            if [[ ${fixture_pids[index]+set} ]]; then break; fi
        else
            jobs -pr > "$tmp/running-pids"
            running=$(<"$tmp/running-pids")
            for index in "${!fixture_pids[@]}"; do
                pid=${fixture_pids[index]}
                if [[ $'\n'$running$'\n' != *$'\n'"$pid"$'\n'* ]]; then break 2; fi
            done
        fi
    done
    pid=${fixture_pids[index]}
    log="$tmp/fixture-$index.log"
    wait "$pid" || status=$?
    if (( status != 0 )); then
        /bin/kill -KILL -- "-$pid" 2>/dev/null || :
        printf 'FAIL %s (status %s)\n' "${fixture_names[index]}" "$status" >&2
        cat "$log" >&2
        if [[ -n $results ]]; then : > "$tmp/timing/${fixture_units[index]}/failed"; fi
        if (( fixture_status == 0 )); then fixture_status=$status; fi
    else
        cat "$log"
    fi
    remove_fixture "$tmp/fixture-$index"
    /bin/rm -f "$log"
    unset 'fixture_pids[index]' 'fixture_names[index]' 'fixture_units[index]'
    fixture_count=$((fixture_count - 1))
}
start_fixture() {
    local unit=$1 name=$2 index=$fixture_next timing=
    shift 2
    if (( fixture_count == fixture_jobs )); then wait_fixture; fi
    if [[ -n $results ]]; then
        timing="$tmp/timing/$unit"
        if [[ ! -d $timing ]]; then
            mkdir "$timing"
            : > "$timing/start"
        fi
    fi
    (
        # Nested fixture jobs stay in this worker's process group.
        set +m
        trap "printf '%s\n' '$index' >&9" EXIT
        tmp="$tmp/fixture-$index"
        mkdir "$tmp"
        export TMPDIR="$tmp"
        # Production scripts use descriptor 9 for their own directory locks.
        ("$@") 9>&-
        if [[ -n $timing ]]; then : > "$timing/$index.end"; fi
    ) > "$tmp/fixture-$index.log" 2>&1 &
    fixture_pids[index]=$!
    fixture_names[index]=$name
    fixture_units[index]=$unit
    fixture_next=$((fixture_next + 1))
    fixture_count=$((fixture_count + 1))
}
schedule_fixture() {
    local group=$1
    shift
    if selected "$group" "$1"; then
        start_fixture "$@"
    fi
}
run_launch_case() {
    prepare_launch_fixture "$tmp"
    assert_launch_case "$@"
}
run_case() {
    if [[ -n $selected_command ]]; then
        if [[ $1 != "$selected_command" || $2 != "$selected_scenario" ]]; then return 0; fi
        trap 'remove_fixture "$tmp"' EXIT
        run_launch_case "$@"
        exit 0
    fi

    start_fixture launch "$1 $2" run_launch_case "$@"
}

schedule_launch_cases() {
for command in install-launchagent uninstall; do
    for scenario in bootout domain stuck relative query query-after foreign foreign-bundle-newline linked-metadata foreign-label foreign-plist foreign-program-with-args bad-program bad-program-arguments link alias other-registration other-registered-program other-registered-arguments; do run_case "$command" "$scenario" 1; done
    for scenario in stop-app-before-bootout stop-metadata-before-bootout stop-app-before-TERM stop-binary-before-TERM stop-binary-before-KILL \
        stop-registration-path stop-registration-program stop-registration-appeared stop-registration-disappeared stop-registration-arguments; do
        run_case "$command" "$scenario" 1
    done
    run_case "$command" stop-stale-mapping 1
    run_case "$command" stop-other-job-mapping 1
    run_case "$command" stop-managed-old-mapping 0
    run_case "$command" stop-managed-old-mapping-lingers 1
    for scenario in absent raced slow-bootout unrelated normal spoofed reuse-during-TERM reuse-during-KILL checkout-newline owned-arguments owned-program-precedence owned-registered-arguments owned-registered-program; do run_case "$command" "$scenario" 0; done
done
for migration in managed custom disabled other unloaded alias; do
    run_case install-launchagent "migrate-$migration" 0
done
run_case install-launchagent migrate-rollback 1
run_case install-launchagent migrate-lookup 1
run_case install-launchagent stageCleanup 0
run_case uninstall foreign-plist-missing 1
run_case install-launchagent empty 1
run_case uninstall missing 0
run_case uninstall uninstall-unwritable 1
run_case uninstall uninstall-late-failure 9
run_case uninstall uninstall-cleanup-failure 0
for scenario in uninstall-app-exchange uninstall-plist-exchange uninstall-app-reappears; do
    run_case uninstall "$scenario" 1
done
for scenario in uninstall-hup uninstall-hup-stuck uninstall-hup-query uninstall-hup-unverified; do
    run_case uninstall "$scenario" 129
done
run_case install-launchagent bootstrap 1
run_case install-launchagent rollback-registration-program 1
run_case install-launchagent bootstrap-arguments-mismatch 1
run_case install-launchagent bootstrap-arguments-match 1
for configuration in directory-edited directory-removed custom-key process-edited managed managed-environment managed-path; do
    run_case install-launchagent "bootstrap-schema-$configuration" 1
done
run_case uninstall bootstrap-schema-managed-environment 0
for throttle in edited removed invalid-type missing ambiguous conflicting-evidence match; do
    run_case install-launchagent "bootstrap-throttle-$throttle" 1
done
run_case uninstall bootstrap-throttle-edited 0
for policy in keepalive-off keepalive-on run-at-load-off run-at-load-on match missing conditional-live conditional-saved pathstate-live recovery inverted; do
    run_case install-launchagent "bootstrap-policy-$policy" 1
done
run_case install-launchagent bootstrap-unloaded 1
run_case install-launchagent bootstrap-fresh 1
run_case install-launchagent bootstrap-disabled 1
run_case install-launchagent bootstrap-registered-disabled 1
run_case install-launchagent signal 143
run_case install-launchagent signal-bootout 129
run_case install-launchagent signal-bootout-stuck 1
run_case install-launchagent bootstrap-query 1
run_case install-launchagent install-plist-after-stop 1
run_case install-launchagent install-plist-same-bytes 1
run_case install-launchagent install-plist-in-place 1
run_case install-launchagent install-plist-move 1
run_case install-launchagent install-plist-publish 1
run_case install-launchagent install-plist-bootstrap-rejected 1
run_case install-launchagent install-plist-bootstrap-success 1
run_case install-launchagent install-plist-bootstrap-foreign-job 1
run_case install-launchagent install-plist-bootstrap-signal 1
run_case install-launchagent install-plist-rollback-target 1
run_case install-launchagent install-plist-rollback-withdraw 1
run_case install-launchagent install-plist-enable 1
run_case install-launchagent install-plist-rollback-bootstrap 1
}

# These writers intentionally share one sandbox, separate from all scenario workers.
test_competing_launch_writers() {
prepare_launch_fixture "$tmp/competing"
export SCENARIO=concurrent
mkfifo first-ready first-release
exec 7<>first-ready 8<>first-release
for command in install-launchagent uninstall; do
    seed_launch_case
    /bin/rm -f first-bootstrap
    INSTALL_WRITER=first /bin/bash install-launchagent.sh > first-output 2>&1 &
    first=$!
    if ! read -r -t 5 ready <&7 || [[ $ready != published ]]; then
        printf 'continue\n' >&8
        wait "$first" || :
        echo 'Concurrent fixture: first installer did not reach bootstrap.' >&2
        cat first-output >&2
        exit 1
    fi
    second_status=0 first_status=0
    INSTALL_WRITER=second /bin/bash "$command.sh" > second-output 2>&1 || second_status=$?
    printf 'continue\n' >&8
    wait "$first" || first_status=$?
    if [[ $first_status != 1 || $second_status != 1 ||
          ! -f registered || ! -d $app || $(<registered) != original ]] ||
       ! cmp -s "$plist" original.plist ||
       ! grep -q 'Cannot lock the LaunchAgents directory' second-output; then
        printf 'Competing %s: expected rejection while the first installer rolls back; got statuses %s, %s.\n' \
            "$command" "$first_status" "$second_status" >&2
        cat first-output second-output events >&2
        exit 1
    fi
    echo "PASS competing $command"
done
}

# Intercept either the old mv call or the exclusive rename in these synthetic fixtures.
copy_package_fixture() {
    cp "$ROOT/"{package-dmg.sh,signing-identity.sh,Package.swift,install-launchagent.sh,launchagent-common.sh} "$1/"
    sed 's|/usr/bin/ruby|ruby|' "$ROOT/lifecycle-paths.sh" > "$1/lifecycle-paths.sh"
}

# DMG publication tests (synthetic slices, no signing or image creation on the host).
test_dmg_publication() {
    set -euo pipefail
    work="$tmp/dmg publication"
    export TMPDIR="$work/stage" HOME="$work/home"
    mkdir -p "$work"/{bin,checkout/Sources/DoorayBoardCore,payload,slices,stage,home}
    copy_package_fixture "$work/checkout"
    cp "$ROOT/Sources/DoorayBoardCore/DomainModels.swift" "$work/checkout/Sources/DoorayBoardCore/"
    version=$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$work/checkout/Sources/DoorayBoardCore/DomainModels.swift")
    dmg="DoorayBoard-$version-universal.dmg"
    printf 'synthetic slice\n' > "$work/payload/DoorayBoard"
    printf '#!/bin/bash\n[[ "$1" == --generate-icon ]]\n' > "$work/payload/DoorayBoardScreenshots"
    cat > "$work/bin/swift" <<'SH'
#!/bin/bash
set -eu
[[ "$1" == build ]] || exit 1
if [[ -n ${BUILD_EVENTS:-} ]]; then printf 'build\n' >> "$BUILD_EVENTS"; fi
if [[ "${!#}" == --show-bin-path ]]; then
    printf '%s\n' "$DMG_FIXTURE/payload"$'\n'
fi
SH
    printf '#!/bin/bash\nprintf "arm64\\n"\n' > "$work/bin/uname"
    printf '#!/bin/bash\nprintf "fixture icon\\n" > "${!#}"\n' > "$work/bin/iconutil"
    cat > "$work/bin/lipo" <<'SH'
#!/bin/bash
set -eu
case "$1" in
    -archs) printf '%s\n' "${2##*.}" ;;
    -create) printf 'synthetic universal binary\n' > "$5" ;;
    -info)
        [[ "$FAIL_PHASE" != diagnostics ]] || exit 1
        printf 'arm64 x86_64\n'
        ;;
    *) [[ "$2" == -verify_arch && -f "$1" ]] ;;
esac
SH
    cat > "$work/bin/codesign" <<'SH'
#!/bin/bash
set -eu
target=${!#}
case "$SIGN_IDENTITY" in
    -) signer=- ;;
    'Developer ID Application: Fixture'|aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa)
        signer=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA ;;
    'Developer ID Application Fixture'|BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB)
        signer=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB ;;
    'DoorayBoard Local Signer'|cccccccccccccccccccccccccccccccccccccccc)
        signer=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC ;;
    *) exit 2 ;;
esac
scope=
case "$FAIL_PHASE:$1" in
    login-*:--force)
        [[ "${@: -5:1}" == --keychain && "${@: -4:1}" == "$HOME/Library/Keychains/login.keychain-db" ]]
        scope=" --keychain $HOME/Library/Keychains/login.keychain-db" ;;
esac
case "$*" in
    "--verify --deep --strict "*) [[ -d "$target" ]]; event=verify-app ;;
    "--force --deep --options runtime --timestamp$scope --sign $signer "*) [[ -d "$target" ]]; event=sign-hardened-app ;;
    "--force --deep$scope --sign $signer "*) [[ -d "$target" ]]; event=sign-app ;;
    "--force --timestamp$scope --sign $signer "*) [[ -f "$target" ]]; event=sign-dmg ;;
    *) exit 2 ;;
esac
if [[ -n ${SIGN_EVENTS:-} ]]; then printf '%s\n' "$event" >> "$SIGN_EVENTS"; fi
SH
    cat > "$work/bin/security" <<'SH'
#!/bin/bash
set -eu
[[ $# == 4 || $# == 5 ]]
[[ "$1 $2 $3 $4" == 'find-identity -v -p codesigning' ]]
if [[ $# == 5 ]]; then
    [[ "$5" == "$HOME/Library/Keychains/login.keychain-db" ]]
    printf 'login\n' >> "$LOOKUP_EVENTS"
    case "$FAIL_PHASE" in
        login-local)
            printf '  1) CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC "DoorayBoard Local Signer"\n' ;;
        login-developer|login-ambiguous)
            printf '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Developer ID Application: Fixture"\n'
            if [[ "$FAIL_PHASE" == login-ambiguous ]]; then
                printf '  2) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "Developer ID Application: Fixture"\n'
            fi ;;
        login-failed) exit 1 ;;
    esac
    exit 0
fi
printf 'search-list\n' >> "$LOOKUP_EVENTS"
case "$FAIL_PHASE" in
    identity-lookup) exit 1 ;;
    login-*)
        printf '  1) DDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDDD "Developer ID Application: Fixture Extra"\n'
        # A common name that happens to be a fingerprint must not win.
        printf '  2) EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"\n'
        exit 0 ;;
esac
cat <<'IDS'
  1) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "Developer ID Application Fixture"
  2) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "Developer ID Application: Fixture"
     2 valid identities found
IDS
SH
    cat > "$work/bin/xcrun" <<'SH'
#!/bin/bash
set -eu
case "$1 $2" in
    'notarytool submit')
        [[ -s "$3" && "$4" == --keychain-profile && "$5" == fixture-notary && "$6" == --wait && $# == 6 ]]
        printf 'submit\n' >> "$SIGN_EVENTS"
        [[ "$FAIL_PHASE" != notarization ]]
        ;;
    'stapler staple')
        [[ -s "$3" && $# == 3 ]]
        printf 'staple\n' >> "$SIGN_EVENTS"
        [[ "$FAIL_PHASE" != stapling ]]
        ;;
    *) exit 2 ;;
esac
SH
    cat > "$work/bin/hdiutil" <<'SH'
#!/bin/bash
set -eu
case "$1" in
    create)
        until [[ "$1" == -srcfolder ]]; do shift; done
        cp "$2/처음 실행 안내.txt" "$DMG_FIXTURE/guide-$PACKAGE_WRITER"
        printf '%s synthetic image\n' "$PACKAGE_WRITER" > "${!#}"
        [[ -z "$DMG_BYTES" ]] || dd if=/dev/null of="${!#}" bs=1 seek="$DMG_BYTES" 2>/dev/null
        [[ "$FAIL_PHASE" != create ]]
        ;;
    verify)
        [[ "$FAIL_PHASE" != verify && -s "$2" ]] || exit 1
        if [[ "$PACKAGE_WRITER" == second ]]; then
            printf 'staged\n' > "$DMG_FIXTURE/second-ready"
        fi
        ;;
    *) exit 2 ;;
esac
SH
    cat > "$work/bin/mv" <<'SH'
#!/bin/bash
set -eu
if [[ ${0##*/} == ruby ]]; then command=/usr/bin/ruby; else command=/bin/mv; fi
[[ -n ${OUTPUT_DIR:-} ]] || exec "$command" "$@"
destination=${!#}
source=${@:(($# - 1)):1}
case "$FAIL_PHASE:${source%/*}:${destination%/*}:${source##*/}" in
    publish-directory:*/backup:*|publish-checksum:*/backup:*|withdraw-directory:*:*/backup:*) ;;
    publish-directory:"$OUTPUT_DIR"/.dooray-board-package.*:"$OUTPUT_DIR":"$DMG_NAME")
        mkdir "$destination"
        printf 'unrelated child\n' > "$destination/keep"
        ;;
    publish-checksum:"$OUTPUT_DIR"/.dooray-board-package.*:"$OUTPUT_DIR":SHA256SUMS.txt)
        printf 'other checksum\n' > "$destination"
        ;;
    restore-directory:*/backup:"$OUTPUT_DIR":"$DMG_NAME")
        mkdir "$destination"
        printf 'unrelated child\n' > "$destination/keep"
        ;;
    backup-directory:"$OUTPUT_DIR":*/backup:"$DMG_NAME"|\
    withdraw-directory:"$OUTPUT_DIR":"$OUTPUT_DIR"/.dooray-board-package.*:"$DMG_NAME")
        /bin/mv -h "$source" "$OUTPUT_DIR/displaced"
        mkdir "$source"
        printf 'unrelated child\n' > "$source/keep"
        ;;
esac
if [[ "$destination" == "$OUTPUT_DIR/SHA256SUMS.txt" && "$source" != */backup/* ]]; then
    case "$FAIL_PHASE" in
        replaced-by-other)
            printf 'other writer\n' > "$OUTPUT_DIR/new-image"
            /bin/mv -f "$OUTPUT_DIR/new-image" "$OUTPUT_DIR/$DMG_NAME"
            exit 1 ;;
        late-directory)
            /bin/mv -h "$OUTPUT_DIR/$DMG_NAME" "$OUTPUT_DIR/displaced"
            mkdir "$OUTPUT_DIR/$DMG_NAME"
            printf 'unrelated child\n' > "$OUTPUT_DIR/$DMG_NAME/keep"
            ;;
        replace|restore-directory|withdraw-directory) exit 1 ;;
        signal)
            [[ $PPID == "${FIXTURE_TARGET_PID:-}" ]] || exit 90
            /bin/kill -TERM "$PPID"
            exit 1 ;;
        concurrent)
            if [[ "$PACKAGE_WRITER" == first ]]; then
                printf 'publishing\n' > "$DMG_FIXTURE/first-ready"
                read -r -t 10 release < "$DMG_FIXTURE/first-release"
                [[ "$release" == continue ]] || exit 1
            fi
            ;;
    esac
fi
if [[ "$FAIL_PHASE" == restore && "$destination" == "$OUTPUT_DIR/$DMG_NAME" ]]; then
    [[ "$source" == */backup/* ]] && exit 1
fi
if [[ "$FAIL_PHASE" == restore && "$destination" == "$OUTPUT_DIR/SHA256SUMS.txt" && "$source" != */backup/* ]]; then
    exit 1
fi
exec "$command" "$@"
SH
    ln -s mv "$work/bin/ruby"
    chmod +x "$work/bin/"* "$work/payload/DoorayBoardScreenshots"
    mv "$work/payload" "$work/payload"$'\n'
    for arch in arm64 x86_64; do
        if ! PATH="$work/bin:$PATH" DMG_FIXTURE="$work" \
            /bin/bash "$work/checkout/package-dmg.sh" --build-slice "$arch" "$work/slices"; then
            echo 'Could not build with a SwiftPM bin path ending in a newline.' >&2
            exit 1
        fi
    done
    fail() {
        printf 'DMG %s: %s\n' "$case_name" "$*" >&2
        if [[ "$case_name" == concurrent ]]; then
            for log in "$work/log-first" "$work/log-second"; do
                [[ ! -f "$log" ]] || cat "$log" >&2
            done
        else
            cat "$work/log" >&2
        fi
        exit 1
    }
    run_package() {
        local status=0 phase="$1" expected_status="$2" writer="${3:-new}" log="$work/log${3:+-$3}"
        shift 3
        PATH="$work/bin:$PATH" OUTPUT_DIR="$output" DMG_NAME="$dmg" FAIL_PHASE="$phase" \
            SIGN_IDENTITY="${package_identity--}" NOTARY_PROFILE="${package_profile-}" \
            DMG_FIXTURE="$work" PACKAGE_WRITER="$writer" DMG_BYTES="${bytes:-}" \
            /bin/bash -c 'export FIXTURE_TARGET_PID=$$; exec /bin/bash "$@"' fixture \
                "$work/checkout/package-dmg.sh" "$@" > "$log" 2>&1 || status=$?
        [[ "$status" == "$expected_status" ]] || fail "expected exit $expected_status, got $status ($writer)"
    }
    package() {
        run_package "$1" "$2" "${3:-}" --from-slices "$work/slices"
    }
    seed_pair() {
        output="$work/$case_name"
        mkdir "$output"
        printf 'previous synthetic image\n' > "$output/$dmg"
        (cd "$output" && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    }
    check_pair() {
        [[ -f "$output/$dmg" ]] || fail 'image disappeared'
        [[ $(<"$output/$dmg") == "$1 synthetic image" ]] || fail "expected $1 image"
        (cd "$output" && shasum -a 256 -c SHA256SUMS.txt >/dev/null) || fail 'image and checksum do not match'
    }
    check_guide() {
        local guide="$work/guide-new"
        [[ -s "$guide" ]] || fail 'missing first-launch guide in the image source'
        grep -Fq 'Applications(응용 프로그램) 폴더로 드래그' "$guide" &&
            grep -Fq '[전체 디스크 접근 권한 설정 열기]' "$guide" &&
            grep -Fq '[세부 설정… → 알림 · 필터 → 멘션 키워드]' "$guide" &&
            grep -Fq '[세부 설정… → 동작 · 시스템 → 로그인 시 자동 시작]' "$guide" ||
            fail 'missing common installation or setup instructions'
        if [[ -n "$package_profile" ]]; then
            if grep -Eq 'Apple 미공증|그래도 열기|com\.apple\.quarantine' "$guide"; then
                fail 'notarized guide still instructs users to bypass macOS security'
            fi
            grep -Fq '응용 프로그램 폴더의 DoorayBoard를 더블 클릭' "$guide" &&
                grep -Fq '실행을 중단' "$guide" ||
                fail 'notarized guide must describe normal launch and what to do if blocked'
        else
            grep -Fq 'Apple 미공증 무료 배포용' "$guide" &&
                grep -Fq '[그래도 열기]' "$guide" &&
                grep -Fq 'xattr -d com.apple.quarantine /Applications/DoorayBoard.app' "$guide" ||
                fail 'non-notarized guide lost its existing first-launch instructions'
        fi
    }
    signing_case() {
        local expected="$5"
        case_name="$1"
        package_identity="$2"
        package_profile="$3"
        seed_pair
        rm -f "$work/guide-new"
        : > "$SIGN_EVENTS"
        : > "$LOOKUP_EVENTS"
        package "${6:-none}" "$4"
        [[ $(<"$SIGN_EVENTS") == "$expected" ]] ||
            fail "expected signing steps: [$expected]; got [$(<"$SIGN_EVENTS")]"
        if [[ "$#" -ge 7 ]]; then
            [[ $(<"$LOOKUP_EVENTS") == "$7" ]] ||
                fail "expected lookup scopes: [$7]; got [$(<"$LOOKUP_EVENTS")]"
        fi
        if [[ "$#" -ge 8 ]]; then
            grep -Fq "$8" "$work/log" || fail "expected diagnostic: $8"
        fi
        if [[ "$4" == 0 ]]; then
            check_pair new
            check_guide
        else
            check_pair previous
        fi
        printf 'PASS DMG signing: %s\n' "$case_name"
    }
    export SIGN_EVENTS="$work/signing-steps" LOOKUP_EVENTS="$work/lookup-steps"
    fingerprint=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
    named_developer='Developer ID Application: Fixture'
    local_fingerprint=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
    local_lookalike='Developer ID Application Fixture'
    signed=$'sign-hardened-app\nverify-app\nsign-dmg'
    notarized="$signed"$'\nsubmit\nstaple'
    signing_case developer-fingerprint "$fingerprint" fixture-notary 0 "$notarized"
    signing_case developer-name "$named_developer" fixture-notary 0 "$notarized"
    signing_case developer-without-profile "$fingerprint" '' 0 "$signed"
    signing_case ad-hoc-without-profile - '' 0 $'sign-app\nverify-app' none ''
    signing_case login-developer-name "$named_developer" fixture-notary 0 "$notarized" login-developer $'search-list\nlogin'
    signing_case login-developer-fingerprint "$fingerprint" '' 0 "$signed" login-developer $'search-list\nlogin'
    signing_case login-default-name 'DoorayBoard Local Signer' '' 0 $'sign-app\nverify-app' login-local login
    signing_case login-local-fingerprint cccccccccccccccccccccccccccccccccccccccc '' 0 $'sign-app\nverify-app' login-local $'search-list\nlogin'
    signing_case login-ambiguous-name "$named_developer" '' 1 '' login-ambiguous $'search-list\nlogin' ambiguous
    signing_case login-lookup-failure "$named_developer" '' 1 '' login-failed $'search-list\nlogin' 'Could not list'
    signing_case local-without-profile "$local_fingerprint" '' 0 $'sign-app\nverify-app'
    signing_case lookalike-without-profile "$local_lookalike" '' 0 $'sign-app\nverify-app'
    signing_case profile-with-ad-hoc - fixture-notary 1 ''
    signing_case profile-with-local "$local_fingerprint" fixture-notary 1 ''
    signing_case profile-with-lookalike "$local_lookalike" fixture-notary 1 ''
    signing_case unknown-fingerprint CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC fixture-notary 1 ''
    signing_case failed-identity-lookup "$fingerprint" fixture-notary 1 '' identity-lookup
    signing_case failed-notarization "$fingerprint" fixture-notary 1 "$signed"$'\nsubmit' notarization
    signing_case failed-stapling "$fingerprint" fixture-notary 1 "$notarized" stapling
    unset package_identity package_profile SIGN_EVENTS LOOKUP_EVENTS

    case_name=empty-argument-with-extra
    seed_pair
    BUILD_EVENTS="$work/build-events" run_package none 2 '' '' unexpected
    [[ ! -e "$work/build-events" ]] || fail 'started building despite invalid arguments'
    check_pair previous

    case_name=coexisting-images
    output="$work/$case_name"
    package none 0 universal
    cp "$output/SHA256SUMS.txt" "$work/universal-checksum"
    PATH="$work/bin:$PATH" OUTPUT_DIR="$output" DMG_UNIVERSAL=0 SIGN_IDENTITY=- NOTARY_PROFILE='' \
        DMG_FIXTURE="$work" PACKAGE_WRITER=native FAIL_PHASE=none DMG_BYTES='' DMG_NAME="DoorayBoard-$version-arm64.dmg" \
        /bin/bash "$work/checkout/package-dmg.sh" > "$work/native.log" 2>&1 || { cat "$work/native.log"; exit 1; }
    cmp -s "$work/universal-checksum" "$output/SHA256SUMS.txt" || fail 'native package replaced Universal checksum'
    (cd "$output" && shasum -a 256 -c SHA256SUMS.txt && shasum -a 256 -c SHA256SUMS-arm64.txt) || fail 'both images must verify'
    package none 0 replacement
    (cd "$output" && shasum -a 256 -c SHA256SUMS.txt && shasum -a 256 -c SHA256SUMS-arm64.txt) || fail 'replacement lost native checksum'
    case_name=replaced-by-other
    seed_pair
    package "$case_name" 1
    [[ $(<"$output/$dmg") == 'other writer' ]] || fail "foreign replacement lost: $(<"$output/$dmg")"
    backups=("$output"/.dooray-board-package.*/backup/"$dmg")
    [[ ${#backups[@]} == 1 && -f ${backups[0]} && $(<"${backups[0]}") == 'previous synthetic image' ]] ||
        fail 'previous image was not retained for recovery'
    (cd "${backups[0]%/*}" && shasum -a 256 -c "$output/SHA256SUMS.txt" >/dev/null) ||
        fail 'previous checksum was not restored'

    for case_name in publish-directory publish-checksum restore-directory backup-directory withdraw-directory late-directory; do
        seed_pair
        cp "$output/SHA256SUMS.txt" "$work/expected-checksum"
        package "$case_name" 1
        ! grep -q '^Created verified DMG:' "$work/log" || fail 'reported successful publication'
        if [[ "$case_name" == publish-checksum ]]; then
            [[ $(<"$output/SHA256SUMS.txt") == 'other checksum' ]] || fail 'intervening checksum was replaced'
            [[ $(<"$output/$dmg") == 'previous synthetic image' ]] || fail 'previous image was not restored'
            backups=("$output"/.dooray-board-package.*/backup/SHA256SUMS.txt)
            cmp -s "$work/expected-checksum" "${backups[0]}" || fail 'previous checksum was not retained'
        else
            [[ -d "$output/$dmg" && $(<"$output/$dmg/keep") == 'unrelated child' &&
                ! -e "$output/$dmg/$dmg" ]] || fail 'intervening directory was moved, removed or modified'
            cmp -s "$work/expected-checksum" "$output/SHA256SUMS.txt" || fail 'previous checksum was not restored'
            if [[ "$case_name" == backup-directory ]]; then
                [[ $(<"$output/displaced") == 'previous synthetic image' ]] || fail 'previous image was lost'
            else
                backups=("$output"/.dooray-board-package.*/backup/"$dmg")
                [[ -f "${backups[0]}" && $(<"${backups[0]}") == 'previous synthetic image' ]] ||
                    fail 'previous image was not retained'
            fi
        fi
        printf 'PASS DMG intervening occupant: %s\n' "$case_name"
    done

    case_name=physical-output
    mkdir -p "$work/logical/out" "$work/physical/sub"
    ln -s "$work/physical/sub" "$work/logical/link"
    output="$work/logical/link/../out"
    package none 0
    [[ -f "$work/physical/out/$dmg" && ! -e "$work/logical/out/$dmg" ]] || fail 'package in wrong directory'
    output="$work/physical/out"
    check_pair new

    for case_name in create verify replace signal diagnostics; do
        seed_pair
        status=1
        [[ "$case_name" != signal ]] || status=143
        package "$case_name" "$status"
        check_pair previous
        if [[ "$case_name" == signal ]]; then
            package none 0
            check_pair new
        fi
    done
    for case_name in image-only checksum-only neither; do
        seed_pair
        cp "$output/SHA256SUMS.txt" "$work/old-checksum"
        [[ "$case_name" == image-only ]] || rm "$output/$dmg"
        [[ "$case_name" == checksum-only ]] || rm "$output/SHA256SUMS.txt"
        package replace 1
        if [[ "$case_name" == image-only ]]; then
            [[ -f "$output/$dmg" && $(<"$output/$dmg") == 'previous synthetic image' ]] || fail 'previous image not restored'
        else
            [[ ! -e "$output/$dmg" ]] || fail 'previously absent image was installed'
        fi
        if [[ "$case_name" == checksum-only ]]; then
            cmp -s "$work/old-checksum" "$output/SHA256SUMS.txt" || fail 'previous checksum not restored'
        else
            [[ ! -e "$output/SHA256SUMS.txt" ]] || fail 'previously absent checksum was installed'
        fi
    done
    case_name=restore
    seed_pair
    package restore 1
    backup=$(sed -n 's/^.*Backup preserved at \(.*\)\.$/\1/p' "$work/log")
    [[ "$backup" == "$output/"* && -f "$backup" && $(<"$backup") == 'previous synthetic image' ]] || fail 'missing preserved backup or recovery path'
    [[ -f "$output/SHA256SUMS.txt" ]] || fail 'second backup was not restored'
    case_name=directory
    seed_pair
    rm "$output/SHA256SUMS.txt"
    mkdir "$output/SHA256SUMS.txt"
    package none 1
    [[ -d "$output/SHA256SUMS.txt" && $(<"$output/$dmg") == 'previous synthetic image' ]] || fail 'directory or image changed'
    case_name=symlink
    seed_pair
    rm "$output/$dmg"
    ln -s "$work/nonexistent" "$output/$dmg"
    package none 1
    [[ -L "$output/$dmg" && ! -e "$work/nonexistent" ]] || fail 'dangling symlink changed'
    case_name=success
    seed_pair
    package none 0
    check_pair new

    case_name=concurrent
    seed_pair
    mkfifo "$work/first-ready" "$work/first-release" "$work/second-ready"
    exec 7<>"$work/first-ready" 8<>"$work/first-release" 6<>"$work/second-ready"
    package concurrent 0 first &
    first=$!
    read -r -t 5 ready <&7 && [[ "$ready" == publishing ]] || fail 'first writer did not reach its checksum rename'

    # The first image is installed, but its checksum is paused. On an unlocked
    # implementation finish both of the second writer's renames before resuming
    # the first. A locked writer must be allowed to finish before we wait.
    if /usr/bin/perl -MFcntl=:flock -e '
        open my $dir, "<", $ARGV[0] or die $!;
        exit(flock($dir, LOCK_EX | LOCK_NB) ? 0 : 1);
    ' "$output"; then
        package concurrent 0 second
        printf 'continue\n' >&8
        wait "$first"
    else
        package concurrent 0 second &
        second=$!
        read -r -t 5 ready <&6 && [[ "$ready" == staged ]] || fail 'second writer did not stage while the first was paused'
        printf 'continue\n' >&8
        wait "$first"
        wait "$second"
    fi
    check_pair second

    case_name=CDPATH
    mkdir -p "$work/search/빌드 결과" "$work/caller/빌드 결과"
    (
        unset CDPATH
        cd "$work/caller"
        output='빌드 결과'
        CDPATH="$work/search" package none 0
        check_pair new
        [[ ! -e "$work/search/$output/$dmg" && ! -e "$work/search/$output/SHA256SUMS.txt" ]] ||
            fail 'package used the CDPATH directory'
    )
    case_name='빌드 결과'
    seed_pair
    sibling="$output"
    output="$sibling"$'\n'
    package none 0
    if [[ ! -f "$output/$dmg" && $(<"$sibling/$dmg") == 'new synthetic image' ]]; then
        fail 'published to the newline-free sibling instead of the requested directory'
    fi
    check_pair new
    output="$sibling"
    check_pair previous

    case_name=size
    seed_pair
    bytes=$((50 * 1024 * 1024 + 1))
    package none 1
    check_pair previous
    bytes=$((bytes - 1))
    package none 0
    [[ $(wc -c < "$output/$dmg") -eq "$bytes" ]] || fail 'wrong size at updater limit'
    (cd "$output" && shasum -a 256 -c SHA256SUMS.txt >/dev/null) || fail 'image and checksum do not match'
    printf 'DMG publication cases passed (including separate native and Universal checksums).\n'
}

# Build through both slice entry points; old output must not become a new release.
test_slice_versions() {
    work="$tmp/slice-versions"
    mkdir -p "$work"/{bin,payload,stage,A/Sources/DoorayBoardCore,B/Sources/DoorayBoardCore,C/Sources/DoorayBoardCore}
    export PATH="$work/bin:$PATH" SLICE_FIXTURE="$work" SIGN_IDENTITY=- NOTARY_PROFILE='' TMPDIR="$work/stage"
    unset SWIFTPM_BUILD_DIR
    for snapshot in A B C; do
        copy_package_fixture "$work/$snapshot"
        version=1.15.0
        [[ "$snapshot" == A ]] || version=1.15.1
        printf 'static let appVersion = "%s"\n' "$version" > "$work/$snapshot/Sources/DoorayBoardCore/DomainModels.swift"
        printf '// Source revision %s\n' "$snapshot" > "$work/$snapshot/Sources/DoorayBoardCore/Additional.swift"
    done
    cat > "$work/bin/stub" <<'SH'
#!/bin/bash
set -euo pipefail
case "${0##*/}" in
    uname) printf '%s\n' "${SLICE_HOST_ARCH:-arm64}" ;;
    swift)
        [[ "$1" == build && "$2" == --package-path ]] || exit 1
        source="$3"
        arch="${SLICE_HOST_ARCH:-arm64}"
        scratch=
        show=false
        while [[ $# -gt 0 ]]; do
            case "$1" in
                --triple) arch="${2%%-*}"; shift ;;
                --scratch-path) scratch=$2; shift ;;
                --show-bin-path) show=true ;;
            esac
            shift
        done
        release="${SWIFTPM_BUILD_DIR:-$scratch}/release"
        [[ $release == "$SLICE_FIXTURE/"* ]] || exit 90
        if $show; then
            if [[ -n ${RACE_SWIFTPM_DIR:-} ]]; then
                shared="$RACE_SWIFTPM_DIR/release"
                [[ $shared == "$SLICE_FIXTURE/"* ]]
                mkdir -p "$shared"
                version=$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$source/Sources/DoorayBoardCore/DomainModels.swift")
                printf '%s %s other revision\n' "$arch" "$version" > "$shared/DoorayBoard"
                cat > "$shared/DoorayBoardScreenshots" <<'ICON'
#!/bin/bash
set -eu
[[ $1 == --generate-icon && $2 == "$TMPDIR/dooray-board-dmg."* ]]
mkdir -p "$2"
printf 'other revision icon\n' > "$2/fixture-icon"
ICON
                chmod +x "$shared/DoorayBoardScreenshots"
            fi
            printf '%s\n' "$release"
            exit
        fi
        if [[ -n ${ABA_SOURCE:-} ]]; then
            cp "$ABA_SOURCE" "$SLICE_FIXTURE/previous-version"
            printf 'static let appVersion = "2.0.0"\n' > "$ABA_SOURCE"
        fi
        version=$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$source/Sources/DoorayBoardCore/DomainModels.swift")
        if [[ -n ${ABA_SOURCE:-} ]]; then cp "$SLICE_FIXTURE/previous-version" "$ABA_SOURCE"; fi
        mkdir -p "$release"
        printf '%s %s\n' "$arch" "$version" > "$release/DoorayBoard"
        cp "$SLICE_FIXTURE/payload/DoorayBoardScreenshots" "$release/"
        ;;
    iconutil)
        if [[ -f $3/fixture-icon ]]; then
            cp "$3/fixture-icon" "${!#}"
        else
            printf '%s\n' "${SLICE_ICON:-fixture icon}" > "${!#}"
        fi ;;
    codesign) [[ -d "${!#}" ]] ;;
    lipo)
        case "$1" in
            -archs) awk '{print $1}' "$2" ;;
            -create)
                if [[ -n ${REPLACE_SLICE:-} ]]; then
                    printf 'x86_64 1.15.0\n' > "$REPLACE_SLICE.next"
                    mv "$REPLACE_SLICE.next" "$REPLACE_SLICE"
                fi
                cat "$2" "$3" > "$5"
                ;;
            -info) awk '{print $1}' "$2" ;;
            *) [[ "$2" == -verify_arch ]] && grep -q "^$3 " "$1" ;;
        esac
        ;;
    hdiutil)
        case "$1" in
            create)
                until [[ "$1" == -srcfolder ]]; do shift; done
                bundle="$2/DoorayBoard.app/Contents"
                {
                    cat "$bundle/MacOS/DoorayBoard"
                    printf 'bundle %s\n' "$(plutil -extract CFBundleShortVersionString raw "$bundle/Info.plist")"
                } > "${!#}"
                ;;
            verify) [[ -s "$2" ]] ;;
            *) exit 2 ;;
        esac
        ;;
esac
SH
    printf '#!/bin/bash\n[[ "$1" == --generate-icon ]]\n' > "$work/payload/DoorayBoardScreenshots"
    chmod +x "$work/bin/stub" "$work/payload/DoorayBoardScreenshots"
    for tool in uname swift iconutil codesign lipo hdiutil; do ln -s stub "$work/bin/$tool"; done
    cat > "$work/bin/awk" <<'SH'
#!/bin/bash
set -euo pipefail
if [[ -n ${BUMP_AFTER_READ:-} && ${!#} == */DomainModels.swift && ! -e "$SLICE_FIXTURE/bumped" ]]; then
    version=$(/usr/bin/awk "$@")
    printf 'static let appVersion = "1.15.1"\n' > "$BUMP_AFTER_READ"
    touch "$SLICE_FIXTURE/bumped"
    printf '%s\n' "$version"
else
    exec /usr/bin/awk "$@"
fi
SH
    cat > "$work/bin/shasum" <<'SH'
#!/bin/bash
set -euo pipefail
if [[ -n ${RACE_EXPORT:-} && ${!#} == DoorayBoard.arm64 && ! -e "$SLICE_FIXTURE/export-replaced" ]]; then
    printf 'arm64 2.0.0\n' > "$RACE_EXPORT/DoorayBoard.next"
    /bin/mv -f "$RACE_EXPORT/DoorayBoard.next" "$RACE_EXPORT/DoorayBoard.arm64"
    touch "$SLICE_FIXTURE/export-replaced"
fi
exec /usr/bin/shasum "$@"
SH
    cat > "$work/bin/mv" <<'SH'
#!/bin/bash
set -euo pipefail
source=${@: -2:1}
destination=${!#}
if [[ -n ${FAIL_SLICE_MANIFEST:-} && "${source%/*}" != */backup &&
      "$source" == "${FAIL_SLICE_MANIFEST%/*}"/.dooray-board-slice.*/DoorayBoard.arm64.manifest &&
      "$destination" == "$FAIL_SLICE_MANIFEST" ]]; then
    if [[ ${SLICE_OCCUPANT:-} == directory ]]; then
        mkdir "$destination"
        printf 'unrelated child\n' > "$destination/keep"
    else
        echo 'Injected final slice manifest move failure' >&2
        exit 47
    fi
fi
if [[ ${0##*/} == ruby ]]; then exec /usr/bin/ruby "$@"; fi
exec /bin/mv "$@"
SH
    ln -s mv "$work/bin/ruby"
    chmod +x "$work/bin/"{awk,shasum,mv}

    shared="$work/shared-swiftpm"
    export_output="$work/isolated-slice"
    SWIFTPM_BUILD_DIR="$shared" RACE_SWIFTPM_DIR="$shared" \
        /bin/bash "$work/A/package-dmg.sh" --build-slice arm64 "$export_output" > "$work/isolated.log" 2>&1 ||
        { cat "$work/isolated.log" >&2; exit 1; }
    [[ $(<"$shared/release/DoorayBoard") == 'arm64 1.15.0 other revision' ]] ||
        { echo 'Fixture did not replace both shared SwiftPM products.' >&2; exit 1; }
    if [[ $(<"$export_output/DoorayBoard.arm64") != 'arm64 1.15.0' ||
          $(<"$export_output/AppIcon.arm64.icns") != 'fixture icon' ]]; then
        echo 'Slice export recorded provenance for another build’s same-version products.' >&2
        exit 1
    fi
    (cd "$export_output" && tail -n +2 DoorayBoard.arm64.manifest | shasum -a 256 -c -)

    # A collision at any export path must leave the whole existing directory alone.
    collision_failures=0
    for scenario in arm64:DoorayBoard.arm64 arm64:AppIcon.arm64.icns arm64:DoorayBoard.arm64.manifest x86_64:AppIcon.x86_64.icns; do
        arch="${scenario%%:*}"
        blocked="${scenario#*:}"
        expected="$work/expected-$blocked"
        output="$work/export-$blocked"
        mkdir -p "$expected/$blocked"
        printf 'unrelated file\n' > "$expected/notes.txt"
        other_arch=arm64
        [[ "$arch" != arm64 ]] || other_arch=x86_64
        printf 'other architecture\n' > "$expected/DoorayBoard.$other_arch"
        for name in "DoorayBoard.$arch" "AppIcon.$arch.icns" "DoorayBoard.$arch.manifest"; do
            if [[ "$name" == "$blocked" ]]; then
                printf 'unrelated child\n' > "$expected/$name/keep.txt"
            else
                printf 'previous %s\n' "$name" > "$expected/$name"
            fi
        done
        cp -R "$expected" "$output"
        status=0
        /bin/bash "$work/A/package-dmg.sh" --build-slice "$arch" "$output" > "$work/export.log" 2>&1 || status=$?
        case_failed=0
        if [[ "$status" == 0 ]]; then
            printf 'Slice export accepted a directory at %s (exit %s).\n' "$blocked" "$status" >&2
            case_failed=1
        fi
        if ! diff -r "$expected" "$output"; then
            printf 'Slice export changed existing files with a directory at %s (exit %s).\n' "$blocked" "$status" >&2
            case_failed=1
        fi
        if [[ "$case_failed" == 0 ]]; then
            printf 'PASS slice export preserves output with a directory at %s.\n' "$blocked"
        else
            cat "$work/export.log" >&2
            collision_failures=$((collision_failures + 1))
        fi
    done
    [[ "$collision_failures" == 0 ]] || exit 1

    original="$work/original-slices"
    /bin/bash "$work/A/package-dmg.sh" --build-slice arm64 "$original"
    /bin/bash "$work/A/package-dmg.sh" --build-slice x86_64 "$original"
    printf 'unrelated file\n' > "$original/notes.txt"
    interrupted_failures=0
    for host in arm64 x86_64; do
        # The native rebuild replaces the icon; the cross-build removes it.
        output="$work/interrupted-$host"
        cp -R "$original" "$output"
        status=0
        SLICE_HOST_ARCH="$host" SLICE_ICON='new icon' FAIL_SLICE_MANIFEST="$output/DoorayBoard.arm64.manifest" \
            /bin/bash "$work/B/package-dmg.sh" --build-slice arm64 "$output" > "$work/interrupted.log" 2>&1 || status=$?
        if [[ "$status" != 47 ]] || ! grep -q 'Injected final slice manifest move failure' "$work/interrupted.log"; then
            printf 'Expected final manifest injection to fail the export (got exit %s).\n' "$status" >&2
            cat "$work/interrupted.log" >&2
            exit 1
        fi
        assembly="$work/recovered-$host"
        case_failed=0
        if ! diff -r "$original" "$output"; then
            echo "Interrupted $host export did not preserve the previous slice set." >&2
            case_failed=1
        fi
        if ! OUTPUT_DIR="$assembly" /bin/bash "$work/A/package-dmg.sh" --from-slices "$output" > "$work/recovered.log" 2>&1; then
            echo "Previous slices could not be assembled after interrupted $host export." >&2
            cat "$work/recovered.log" >&2
            case_failed=1
        else
            printf 'arm64 1.15.0\nx86_64 1.15.0\nbundle 1.15.0\n' |
                cmp - "$assembly/DoorayBoard-1.15.0-universal.dmg" || case_failed=1
            (cd "$assembly" && shasum -a 256 -c SHA256SUMS.txt) || case_failed=1
        fi
        if [[ "$case_failed" == 0 ]]; then
            printf 'PASS interrupted %s slice export preserves a usable set.\n' "$host"
        else
            interrupted_failures=$((interrupted_failures + 1))
        fi
    done
    [[ "$interrupted_failures" == 0 ]] || exit 1

    output="$work/occupied-slices"
    cp -R "$original" "$output"
    status=0
    SLICE_OCCUPANT=directory FAIL_SLICE_MANIFEST="$output/DoorayBoard.arm64.manifest" \
        /bin/bash "$work/B/package-dmg.sh" --build-slice arm64 "$output" > "$work/occupied.log" 2>&1 || status=$?
    blocked="$output/DoorayBoard.arm64.manifest"
    backups=("$output"/.dooray-board-slice.*/backup/DoorayBoard.arm64.manifest)
    if [[ "$status" != 1 || ! -d "$blocked" || $(<"$blocked/keep") != 'unrelated child' ||
        -e "$blocked/DoorayBoard.arm64.manifest" ]] ||
        ! cmp -s "$original/DoorayBoard.arm64.manifest" "${backups[0]}" ||
        ! cmp -s "$original/DoorayBoard.arm64" "$output/DoorayBoard.arm64" ||
        ! cmp -s "$original/AppIcon.arm64.icns" "$output/AppIcon.arm64.icns"; then
        echo 'Slice export did not preserve the intervening directory and previous artifacts.' >&2
        cat "$work/occupied.log" >&2
        exit 1
    fi
    printf 'PASS slice export preserves an intervening directory and previous artifacts.\n'

    ABA_SOURCE="$work/A/Sources/DoorayBoardCore/DomainModels.swift" OUTPUT_DIR="$work/aba" \
        /bin/bash "$work/A/package-dmg.sh" > "$work/aba.log" 2>&1 || { cat "$work/aba.log" >&2; exit 1; }
    image="$work/aba/DoorayBoard-1.15.0-universal.dmg"
    if ! printf 'arm64 1.15.0\nx86_64 1.15.0\nbundle 1.15.0\n' | cmp -s - "$image"; then
        printf 'Transient version change affected a compiled slice:\n' >&2
        [[ ! -f "$image" ]] || cat "$image" >&2
        exit 1
    fi

    race_export="$work/race-export"
    mkdir "$race_export"
    RACE_EXPORT="$race_export" /bin/bash "$work/A/package-dmg.sh" --build-slice arm64 "$race_export"
    [[ -f "$work/export-replaced" ]] || { echo 'Fixture did not replace the exported slice during hashing.' >&2; exit 1; }
    if [[ $(<"$race_export/DoorayBoard.arm64") != 'arm64 1.15.0' ]]; then
        echo 'An external writer substituted a different binary during export.' >&2
        exit 1
    fi

    slices="$work/reused"
    "$work/A/package-dmg.sh" --build-slice arm64 "$slices"
    "$work/A/package-dmg.sh" --build-slice x86_64 "$slices"
    "$work/B/package-dmg.sh" --build-slice arm64 "$slices"
    mixed=0
    OUTPUT_DIR="$work/mixed" "$work/B/package-dmg.sh" --from-slices "$slices" > "$work/mixed.log" 2>&1 || mixed=$?
    dmg=DoorayBoard-1.15.1-universal.dmg

    "$work/B/package-dmg.sh" --build-slice x86_64 "$slices"
    cp -R "$work/B" "$work/archive-copy"
    mkdir -p "$work/search/reused"
    (
        cd "$work" || exit 1
        CDPATH="$work/search" OUTPUT_DIR="$work/fresh" \
            ./archive-copy/package-dmg.sh --from-slices reused
    ) > "$work/fresh.log" 2>&1 || { cat "$work/fresh.log" >&2; exit 1; }
    printf 'arm64 1.15.1\nx86_64 1.15.1\nbundle 1.15.1\n' | cmp - "$work/fresh/$dmg"
    (cd "$work/fresh" && shasum -a 256 -c SHA256SUMS.txt)

    failed=0
    if [[ "$mixed" == 0 || -e "$work/mixed/$dmg" || -e "$work/mixed/SHA256SUMS.txt" ]]; then
        printf 'Reused stale x86_64 slice: expected rejection with no artifacts, got exit %s\n' "$mixed" >&2
        if [[ -f "$work/mixed/$dmg" ]]; then
            cat "$work/mixed/$dmg" >&2
            (cd "$work/mixed" && shasum -a 256 -c SHA256SUMS.txt) >&2
        fi
        failed=1
    fi
    "$work/C/package-dmg.sh" --build-slice arm64 "$slices"
    if OUTPUT_DIR="$work/same-version" "$work/C/package-dmg.sh" --from-slices "$slices" > "$work/same-version.log" 2>&1 ||
        [[ -e "$work/same-version/$dmg" || -e "$work/same-version/SHA256SUMS.txt" ]]; then
        printf 'Expected rejection of different source with the same version.\n' >&2
        failed=1
    fi
    "$work/C/package-dmg.sh" --build-slice x86_64 "$slices"
    printf 'x86_64 1.15.0\n' > "$slices/DoorayBoard.x86_64"
    if OUTPUT_DIR="$work/replaced" "$work/C/package-dmg.sh" --from-slices "$slices" > "$work/replaced.log" 2>&1; then
        printf 'Expected rejection when binary did not match its recorded provenance.\n' >&2
        failed=1
    fi

    script_name='빌드 소스'
    script_path="$script_name"$'\n'
    cp -R "$work/B" "$work/$script_path"
    cp -R "$work/B" "$work/$script_name"
    mkdir -p "$work/search/$script_name"
    (
        unset CDPATH
        cd "$work" || exit 1
        status=0
        CDPATH="$work/search" OUTPUT_DIR="$work/cdpath-source" "$script_name/package-dmg.sh" > "$work/source.log" 2>&1 || status=$?
        if [[ "$status" != 0 || ! -f "$work/cdpath-source/$dmg" ]]; then
            printf 'SCRIPT_DIR used CDPATH instead of the caller directory.\n' >&2
            cat "$work/source.log" >&2
            exit 1
        fi
        printf 'arm64 1.15.1\nx86_64 1.15.1\nbundle 1.15.1\n' | cmp - "$work/cdpath-source/$dmg" || exit 1
    ) || failed=1
    (
        unset CDPATH
        cd "$work" || exit 1
        status=0
        # The sibling with no trailing newline must never be read.
        printf 'static let appVersion = "9.9.9"\n' > "$work/$script_name/Sources/DoorayBoardCore/DomainModels.swift"
        OUTPUT_DIR="$work/newline-source" "$script_path/package-dmg.sh" > "$work/source.log" 2>&1 || status=$?
        if [[ "$status" != 0 || ! -f "$work/newline-source/$dmg" || -e "$work/newline-source/DoorayBoard-9.9.9-universal.dmg" ]]; then
            printf 'SCRIPT_DIR lost the trailing newline.\n' >&2
            cat "$work/source.log" >&2
            exit 1
        fi
        printf 'arm64 1.15.1\nx86_64 1.15.1\nbundle 1.15.1\n' | cmp - "$work/newline-source/$dmg" || exit 1
    ) || failed=1
    cp -R "$work/A" "$work/version-bump"
    bump_source="$work/version-bump/Sources/DoorayBoardCore/DomainModels.swift"
    bump_output="$work/version-bump-output"
    BUMP_AFTER_READ="$bump_source" OUTPUT_DIR="$bump_output" \
        /bin/bash "$work/version-bump/package-dmg.sh" > "$work/version-bump.log" 2>&1 ||
        { cat "$work/version-bump.log" >&2; exit 1; }
    [[ -f "$work/bumped" ]] || { echo 'Fixture did not bump the version after the first read.' >&2; exit 1; }
    artifact="$bump_output/DoorayBoard-1.15.0-universal.dmg"
    if ! printf 'arm64 1.15.0\nx86_64 1.15.0\nbundle 1.15.0\n' | cmp -s - "$artifact"; then
        echo 'Expected matching executable, bundle and filename versions after version bump.' >&2
        failed=1
    fi
    (cd "$bump_output" && shasum -a 256 -c SHA256SUMS.txt) || failed=1

    race_slices="$work/race-slices"
    "$work/B/package-dmg.sh" --build-slice arm64 "$race_slices"
    "$work/B/package-dmg.sh" --build-slice x86_64 "$race_slices"
    REPLACE_SLICE="$race_slices/DoorayBoard.x86_64" OUTPUT_DIR="$work/raced" \
        "$work/B/package-dmg.sh" --from-slices "$race_slices" > "$work/raced.log" 2>&1 ||
        { cat "$work/raced.log" >&2; exit 1; }
    [[ $(<"$race_slices/DoorayBoard.x86_64") == 'x86_64 1.15.0' ]] ||
        { echo 'Fixture did not replace the slice at assembly.' >&2; exit 1; }
    if ! cmp -s "$work/fresh/$dmg" "$work/raced/$dmg"; then
        echo 'Expected verified slice bytes after the shared slice was replaced.' >&2
        cat "$work/raced/$dmg" >&2
        failed=1
    fi
    (cd "$work/raced" && shasum -a 256 -c SHA256SUMS.txt)
    [[ "$failed" == 0 ]] || exit 1
    printf 'DMG slice exports, source provenance and script paths: 18 cases passed.\n'
}

# Run the checker itself without compiling or running Swift code.
test_static_scanner() {
    work="$tmp/static-scanner"
    mkdir -p "$work/bin" "$work/Tests/Fixtures" "$work/.githooks" \
        "$work/Sources/DoorayBoardCore" "$work/Sources/DoorayBoardUI"
    # Keep the real driver's shell lint inputs, not the rest of the repository.
    cp "$ROOT/"*.sh "$work/"
    cp "$ROOT/Tests/"*.sh "$work/Tests/"
    cp "$ROOT/Tests/Fixtures/"*.sh "$work/Tests/Fixtures/"
    cp "$ROOT/.githooks/commit-msg" "$work/.githooks/"
    export compiler_calls="$work/compiler-calls"
    cat > "$work/bin/unexpected-compiler" <<'SH'
#!/bin/bash
printf '%s\n' "${0##*/}" >> "$compiler_calls"
exit 97
SH
    chmod +x "$work/bin/unexpected-compiler"
    for tool in swift swiftc clang lipo; do ln -s unexpected-compiler "$work/bin/$tool"; done
    export PATH="$work/bin:$PATH"

    signing_fixture="$work/Tests/test-signing-setup-race.sh"
    printf '\nif\n' >> "$signing_fixture"
    status=0
    /bin/bash "$work/test.sh" > "$work/lint.log" 2>&1 || status=$?
    if [[ $status != 2 || -e $compiler_calls ]] ||
        ! grep -Fq 'Tests/test-signing-setup-race.sh:' "$work/lint.log"; then
        printf 'Expected the malformed signing fixture to fail lint before compilation; got exit %s.\n' "$status" >&2
        cat "$work/lint.log" >&2
        exit 1
    fi

    run_scanner() {
        /bin/bash "$work/test-checks.sh" scanner-fixtures
    }

    fixture="$work/Sources/DoorayBoardCore/ScannerFixture.swift"
    panel="$work/Sources/DoorayBoardUI/QuickControlPanel.swift"
    sharing_assignment='func setSharing(_ panel: NSPanel) { panel.sharingType = .none }'
    sharing_diagnostic='QuickControlPanel.swift must enforce window sharingType'
    reset_panel() {
        printf '%s\n' 'import AppKit' "$sharing_assignment" > "$panel"
    }
    reset_panel
    printf '%s\n' 'let url = "https://example.com" // Date() is forbidden in this module.' > "$fixture"
    run_scanner > "$work/clean.log" 2>&1 || { cat "$work/clean.log" >&2; exit 1; }

    expect_static_rejection() {
        local diagnostic=$1 status=0
        run_scanner > "$work/rejected.log" 2>&1 || status=$?
        if [[ $status != 1 ]] || ! grep -Fq "$diagnostic" "$work/rejected.log"; then
            printf 'Expected exit 1 and %s; got exit %s\n' "$diagnostic" "$status" >&2
            cat "$work/rejected.log" >&2
            return 1
        fi
    }
    printf '%s\n' 'let mode = SQLITE_OPEN_READWRITE' > "$fixture"
    expect_static_rejection 'Forbidden SQLITE_OPEN_READWRITE'

    failed=0
    for statement in 'import  AppKit' 'import /* platform */ AppKit' $'import\tCarbon' \
        $'import /* multi\nline */ SQLite3' 'import class AppKit.NSView' 'import `SwiftUI`' \
        'let d = Date.now' 'let t = CFAbsoluteTimeGetCurrent()' 'let n = NSDate()' \
        'let f = Date(timeIntervalSinceNow: 5)'; do
        printf '%s\n' "$statement" > "$fixture"
        expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1
    done
    printf '%s\n' 'import Foundation // import AppKit' '/* import  SwiftUI */' > "$fixture"
    run_scanner > "$work/import.log" 2>&1 || { cat "$work/import.log" >&2; failed=1; }

    cat > "$fixture" <<'SWIFT'
// Ordinary interpolation example: \(Date())
let value = 1 // Raw interpolation example: \#(Date())
let url = "https://example.com" // Multiline interpolation example: \##(Date())
let interpolated = "\(value)" // Ordinary interpolation example: \(Date())
let multiline = """
    \(value // Interpolation example: \(Date())
    )
    """ // Interpolation example: \(Date())
SWIFT
    if ! run_scanner > "$work/line-comment.log" 2>&1; then
        echo 'Line comments that show interpolation must not violate Core purity.' >&2
        cat "$work/line-comment.log" >&2
        failed=1
    fi

    printf '%s\n' 'let url = "https://example.com \(Date())"' > "$fixture"
    expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

    printf '%s\n' 'let url = #"\#("https://example.com") \#(Date())"# // interpolation: \(1)' > "$fixture"
    expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

    cat > "$fixture" <<'SWIFT'
let multiline = """
    // This is string content, not a line comment: \(Date())
    """
SWIFT
    expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

    cat > "$fixture" <<'SWIFT'
let multiline = #"""
    \#("https://example.com")
    \#(
        /* A real block comment within the interpolation. */ Date()
    )
    """#
SWIFT
    expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

    rm "$fixture"
    ln -s "$work/missing.swift" "$fixture"
    expect_static_rejection 'Could not scan Swift source' || failed=1
    rm "$fixture"
    cat > "$fixture" <<'SWIFT'
/* Date() */
let ratio = 1/2 /* Date() */
let value = /* outside
    /* nested */ Date()
    // Date() */ 0
SWIFT
    if ! run_scanner > "$work/block-comment.log" 2>&1; then
        echo 'Block comments that mention forbidden constructs must not violate Core purity.' >&2
        cat "$work/block-comment.log" >&2
        failed=1
    fi

    printf '%s\n' 'let value = /* outer /* inner */ still outer */ Date()' > "$fixture"
    expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

    printf '%s\n' 'let value = #"\#(/* comment */ Date())"#' > "$fixture"
    expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

    printf '%s\n' 'let opening = /* comment */ "/*"; let value = Date(); let closing = "*/"' > "$fixture"
    expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

    printf '%s\n' '// Readable Swift source' > "$fixture"
    printf '%s\n' '/* sharingType must be set by the panel. */' > "$work/Sources/DoorayBoardUI/QuickControlPanel.swift"
    expect_static_rejection 'QuickControlPanel.swift must enforce window sharingType' || failed=1
    printf '%s\n' 'let ratio = 1/2 /* sharingType */' > "$work/Sources/DoorayBoardUI/QuickControlPanel.swift"
    expect_static_rejection 'QuickControlPanel.swift must enforce window sharingType' || failed=1

    printf '%s\n' 'import AppKit' \
        'func ratio(총량: Int, 수량: Int) -> Int { 총량/수량 } // makeKeyAndOrderFront' > "$panel"
    printf '%s\n' 'func setSharing(_ panel: NSPanel) { panel.sharingType = .none }' >> "$panel"
    if ! run_scanner > "$work/unicode-comment.log" 2>&1; then
        echo 'A line comment after unspaced division of Korean identifiers must not violate focus protection.' >&2
        cat "$work/unicode-comment.log" >&2
        failed=1
    fi
    printf '%s\n' 'import AppKit' \
        'func ratio(총량: Int, 수량: Int) -> Int { 총량/수량 }' \
        'func setSharing(_ panel: NSPanel) { panel.sharingType = .none }' \
        'func show(_ panel: NSPanel) { panel.makeKeyAndOrderFront(nil) }' > "$panel"
    expect_static_rejection 'Forbidden makeKeyAndOrderFront' || failed=1

    expect_for_ending() {
        expect_static_rejection "$1" || { printf 'Line ending: %s\n' "$ending" >&2; failed=1; }
    }
    for ending in LF CRLF CR; do
        case $ending in
            LF) newline=$'\n' ;;
            CRLF) newline=$'\r\n' ;;
            CR) newline=$'\r' ;;
        esac

        reset_panel
        printf '%s' 'import Foundation' "$newline" '// Create a timestamp.' "$newline" \
            'let value = Date()' "$newline" > "$fixture"
        expect_for_ending 'DoorayBoardCore purity invariant violated'

        printf '%s' '// Date() is forbidden.' "$newline" '// Date() is still forbidden.' "$newline" > "$fixture"
        printf '%s' 'import AppKit' "$newline" "$sharing_assignment" "$newline" \
            '// Do not steal focus.' "$newline" \
            'func show(_ panel: NSPanel) { panel.makeKeyAndOrderFront(nil) }' "$newline" > "$panel"
        expect_for_ending 'Forbidden makeKeyAndOrderFront'

        printf '%s' 'import AppKit' "$newline" "$sharing_assignment" "$newline" \
            '// Do not call makeKeyAndOrderFront.' "$newline" > "$panel"
        if ! run_scanner > "$work/line-ending.log" 2>&1; then
            printf 'Comment-only forbidden tokens must be ignored with %s line endings.\n' "$ending" >&2
            cat "$work/line-ending.log" >&2
            failed=1
        fi

        printf '%s' 'import AppKit' "$newline" 'let url = "https://example.com"' "$newline" \
            "$sharing_assignment" "$newline" > "$panel"
        if ! run_scanner > "$work/line-ending.log" 2>&1; then
            printf 'A required token on the next %s line after a URL must be accepted.\n' "$ending" >&2
            cat "$work/line-ending.log" >&2
            failed=1
        fi

        printf '%s' 'import AppKit' "$newline" \
            'let url = "https://example.com" // sharingType = .none' "$newline" > "$panel"
        expect_for_ending "$sharing_diagnostic"

        printf '%s' 'import AppKit' "$newline" \
            'let url = "https://example.com"; '"$sharing_assignment" "$newline" > "$panel"
        expect_for_ending "$sharing_diagnostic"
    done

    slash_operator=$'infix operator /?!\nfunc /?!(lhs: Int, rhs: Int) -> Int { lhs / rhs }\nprefix operator /+\nprefix func /+<T>(value: T) -> T { value }'
    for slash_expression in \
        'var value = 4; value /= 2' \
        'var value = 4; value /=/* divisor */2' \
        'var value = 4; value /= "/tmp".count' \
        'var value = 4; value /* Dividend. */ /= "/tmp".count' \
        'let value = 4 /?! 2' \
        'let value = /+2' \
        'let value = /+"x"' \
        'let value = /+"/* comment-looking */"' \
        'let value = /+##"x"##' \
        $'let value = /+"""\n    x\n    """' \
        'let value = /+[1]' \
        'let value = /+[1: 2]' \
        'let value = /+{ 1 }' \
        'let value = /+\String.count' \
        'let value: Int? = /+.some(1)' \
        'let value = /+#fileID' \
        'let copy = 4; let value = copy/2' \
        'let 총량 = 4, 수량 = 2; let value = 총량/수량' \
        'let 총량return = 4; let value = 총량return/"/*".count' \
        'let 수량 = 2; let value = /+수량' \
        'let 🧮 = 4, 🔢 = 2; let value = 🧮/🔢'; do
        reset_panel
        printf '%s\nfunc slashFixture() { %s /* Date() */; _ = value }\n' \
            "$slash_operator" "$slash_expression" > "$fixture"
        if ! run_scanner > "$work/slash-operator.log" 2>&1; then
            printf 'A block comment after %s must not violate Core purity.\n' "$slash_expression" >&2
            cat "$work/slash-operator.log" >&2
            failed=1
        fi

        printf 'import Foundation\n%s\nfunc slashFixture() { %s /* comment */; _ = value; _ = Date() }\n' \
            "$slash_operator" "$slash_expression" > "$fixture"
        expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

        printf '%s\n' '// Readable Swift source' > "$fixture"
        printf '%s\nfunc slashFixture() { %s /* sharingType */; _ = value }\n' \
            "$slash_operator" "$slash_expression" > "$panel"
        expect_static_rejection 'QuickControlPanel.swift must enforce window sharingType' || failed=1
    done

    printf '%s\n' '// Readable Swift source' > "$fixture"
    quoted_operand='let url = /+"https://example.com"'
    printf '%s\n' 'import AppKit' "$slash_operator" "$quoted_operand; $sharing_assignment" > "$panel"
    expect_static_rejection "$sharing_diagnostic" || failed=1
    printf '%s\n' 'import AppKit' "$slash_operator" "$quoted_operand" "$sharing_assignment" > "$panel"
    if ! run_scanner > "$work/prefix-operand-cutoff.log" 2>&1; then
        echo 'A real sharingType on the line after a quoted prefix operand must satisfy the check.' >&2
        cat "$work/prefix-operand-cutoff.log" >&2
        failed=1
    fi

    printf '%s\n' 'import Foundation' "$slash_operator" 'let value = /+"\(/* comment */ Date())"' > "$fixture"
    expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

    mixed_operator=$(/usr/bin/perl -e 'binmode STDOUT, ":encoding(UTF-8)"; print "/+\x{a1}\x{300}\x{2016}\x{1dc0}\x{2794}?\x{20d0}\x{2e00}\x{fe0f}\x{3030}\x{fe20}\x{e0100}"')
    for unicode_operator in 'prefix /×' 'infix /⊕' "prefix $mixed_operator"; do
        fixity=${unicode_operator%% *}
        operator=${unicode_operator#* }
        if [[ $fixity == prefix ]]; then
            definition="prefix func $operator(value: Int) -> Int { value }"
            expression="${operator}수량"
        else
            definition="func $operator(lhs: Int, rhs: Int) -> Int { lhs + rhs }"
            expression="수량 $operator \"/tmp\".count"
        fi
        printf '%s\n' "$fixity operator $operator // Date()" "$definition" \
            "func slashFixture(수량: Int) -> Int { $expression/* Date() */ }" > "$fixture"
        reset_panel
        if ! run_scanner > "$work/unicode-operator.log" 2>&1; then
            printf 'Comments after Swift operator %s must not violate Core purity.\n' "$operator" >&2
            cat "$work/unicode-operator.log" >&2
            failed=1
        fi

        printf '%s\n' 'import Foundation' "$fixity operator $operator" "$definition" \
            "func slashFixture(수량: Int) -> Int { _ = $expression/* comment */; _ = Date(); return 0 }" > "$fixture"
        expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

        printf '%s\n' '// Readable Swift source' > "$fixture"
        printf '%s\n' "$fixity operator $operator" "$definition" \
            "func slashFixture(수량: Int) -> Int { $expression/* sharingType */ }" > "$panel"
        expect_static_rejection "$sharing_diagnostic" || failed=1

        printf '%s\n' 'import AppKit' "$fixity operator $operator" "$definition" \
            "func slashFixture(수량: Int) -> Int { $expression/* comment */ }; $sharing_assignment" > "$panel"
        if ! run_scanner > "$work/unicode-operator.log" 2>&1; then
            printf 'A real sharingType following Swift operator %s must satisfy the check.\n' "$operator" >&2
            cat "$work/unicode-operator.log" >&2
            failed=1
        fi
    done
    for regex in ' /fi\/xture/' ' /총량\/수량/' ' /= "literal/' ' #/fixture/#' $' ##/\n  fixture /# " /* \\/##\n/##' '/"/'; do
        printf 'func fixturePattern() -> Regex<Substring> { return%s /* Date() */ }\n' "$regex" > "$fixture"
        reset_panel
        if ! run_scanner > "$work/regex-comment.log" 2>&1; then
            printf 'A block comment after %s must not violate Core purity.\n' "$regex" >&2
            cat "$work/regex-comment.log" >&2
            failed=1
        fi

        printf 'import Foundation\nfunc fixturePattern() -> Regex<Substring> { return%s /* comment */ }; let value = Date()\n' "$regex" > "$fixture"
        expect_static_rejection 'DoorayBoardCore purity invariant violated' || failed=1

        printf '%s\n' '// Readable Swift source' > "$fixture"
        printf '%s\n' 'import AppKit' > "$panel"
        printf '\nfunc fixturePattern() -> Regex<Substring> { return%s /* sharingType */ }\n' "$regex" >> "$panel"
        expect_static_rejection 'QuickControlPanel.swift must enforce window sharingType' || failed=1

        reset_panel
        printf '\nfunc fixturePattern() -> Regex<Substring> { return%s /* sharingType */ }\n' "$regex" >> "$panel"
        if ! run_scanner > "$work/regex-comment.log" 2>&1; then
            printf 'A real sharingType must still satisfy the check alongside %s.\n' "$regex" >&2
            cat "$work/regex-comment.log" >&2
            failed=1
        fi
    done

    if [[ -e $compiler_calls ]]; then
        echo 'The static scanner must not invoke Swift or native compilers:' >&2
        cat "$compiler_calls" >&2
        failed=1
    fi
    [[ $failed == 0 ]] || exit 1
    printf 'Shell lint: malformed signing fixture rejected before compilation.\n'
    printf 'Static scanner: 143 compiler-free cases passed.\n'
}

# Exercise the actual publish verification shell and both onboarding surfaces.
test_release_artifact() {
    work="$tmp/release-artifact"
    mkdir -p "$work/dist"
    awk '
        /^      - name: Verify tag and downloaded package$/ { step=1; next }
        step && /^        run: \|$/ { body=1; next }
        body && /^          / { print substr($0, 11); next }
        body { exit }
    ' "$ROOT/.github/workflows/release.yml" > "$work/verify"
    awk '
        /<<.NOTES.$/ { body=1; next }
        /^          NOTES$/ { exit }
        body { print substr($0, 11) }
    ' "$ROOT/.github/workflows/release.yml" > "$work/notes"
    cd "$work"
    git init -q
    git -c core.hooksPath=/dev/null commit -qm fixture --allow-empty
    EXPECTED_SHA="$(git rev-parse HEAD)"
    export EXPECTED_SHA TAG_NAME=v1.15.0
    dmg=DoorayBoard-1.15.0-universal.dmg
    size=$((50 * 1024 * 1024))
    failed=0
    for bytes in "$size" "$((size + 1))"; do
        dd if=/dev/null of="dist/$dmg" bs=1 seek="$bytes" 2>/dev/null
        (cd dist && shasum -a 256 "$dmg" > SHA256SUMS.txt)
        status=0
        bash -eo pipefail "$work/verify" > "$work/log" 2>&1 || status=$?
        if [[ "$bytes" == "$size" && "$status" != 0 || "$bytes" != "$size" && "$status" == 0 ]]; then
            printf 'Release DMG size %s: unexpected exit %s\n' "$bytes" "$status" >&2
            cat "$work/log" >&2
            failed=1
        fi
    done
    for guide in "$work/notes" "$tmp/dmg publication/guide-new"; do
        if ! tr -d '`*[]' < "$guide" | grep -Fq '세부 설정… → 동작 · 시스템 → 로그인 시 자동 시작' ||
            ! tr -d '`*[]' < "$guide" | grep -Fq '세부 설정… → 알림 · 필터 → 멘션 키워드'; then
            printf 'Incorrect settings routes in %s\n' "${guide##*/}" >&2
            failed=1
        fi
    done
    [[ "$failed" == 0 ]] || exit 1
    printf 'Release artifact: 2 size and 2 onboarding cases passed.\n'
}

# Tag verification tests (run the workflow's actual verification shell block).
test_tag_verification() {
    set -euo pipefail
    work="$tmp/tag-verification"
    mkdir -p "$work/repo"/{docs,Sources/DoorayBoardCore}
    verify="$work/verify-release-source.sh"
    awk '
        /^      - name: Verify release tag & version metadata$/ { step=1; next }
        step && /^        run: \|$/ { body=1; next }
        body && /^          / { print substr($0, 11); next }
        body { exit }
    ' "$ROOT/.github/workflows/release.yml" > "$verify"
    [[ -s "$verify" ]] || { echo 'Release verification shell step missing' >&2; exit 1; }
    cd "$work/repo"
    cp "$ROOT/"{bump-version.sh,lifecycle-paths.sh,README.md,AGENTS.md,build.sh} .
    cp "$ROOT/docs/"{PARITY_MATRIX.md,USAGE.md} docs/
    cp "$ROOT/Sources/DoorayBoardCore/DomainModels.swift" Sources/DoorayBoardCore/
    version=$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' Sources/DoorayBoardCore/DomainModels.swift)
    export TAG_NAME="v$version" GITHUB_OUTPUT="$work/workflow-output" VERSION_CHECKER="$ROOT/bump-version.sh"
    version_files=(README.md AGENTS.md docs/PARITY_MATRIX.md docs/USAGE.md Sources/DoorayBoardCore/DomainModels.swift)
    git init -q
    git add -- "${version_files[@]}" build.sh
    original=$(echo original | git commit-tree "$(git write-tree)")
    git tag "$TAG_NAME" "$original"
    printf 'same version, different commit\n' > marker
    git add marker
    replacement=$(echo replacement | git commit-tree "$(git write-tree)" -p "$original")
    git update-ref HEAD "$replacement"
    git tag -f "$TAG_NAME" >/dev/null
    # Current checkout matches the moved tag, not the event that queued the run.
    verify_case() {
        local name="$1" event="$2" trigger="$3" outcome=0
        : > "$GITHUB_OUTPUT"
        EVENT_NAME="$event" EVENT_SHA="$trigger" bash -e "$verify" > "$work/log" 2>&1 || outcome=$?
        if [[ "$4" == pass ]]; then
            if [[ "$outcome" == 0 && $(<"$GITHUB_OUTPUT") == "sha=$replacement" ]]; then return; fi
        elif [[ "$outcome" != 0 && ! -s "$GITHUB_OUTPUT" ]] && grep -Fq "$4" "$work/log"; then
            return
        fi
        printf 'Tag %s: unexpected verification (exit %s, output %s)\n' "$name" "$outcome" "$(<"$GITHUB_OUTPUT")" >&2
        cat "$work/log" >&2
        exit 1
    }
    verify_case moved push "$original" 'does not match the tag push event'
    verify_case matching push "$replacement" pass
    git tag -fam 'Annotated release tag' "$TAG_NAME" >/dev/null
    annotated=$(git rev-parse "refs/tags/$TAG_NAME")
    verify_case annotated push "$annotated" pass
    verify_case invalid-object push "$(git rev-parse HEAD:marker)" 'resolve the tag push event SHA'
    verify_case manual workflow_dispatch "$original" pass

    : > "$GITHUB_OUTPUT"
    DRY_RUN=true TAG_NAME='' EVENT_NAME=workflow_dispatch EVENT_SHA="$replacement" \
        bash -e "$verify" > "$work/log" 2>&1 || { cat "$work/log" >&2; exit 1; }
    [[ $(<"$GITHUB_OUTPUT") == "$(printf 'tag=v%s\nsha=%s' "$version" "$replacement")" ]] || exit 1
    DRY_RUN=true TAG_NAME='' verify_case wrong-dispatch-sha workflow_dispatch "$original" 'does not match the dispatch commit'
    DRY_RUN=false TAG_NAME='' verify_case untagged-publication workflow_dispatch "$replacement" 'requires a tag'

    max=9223372036854775807
    overflow=9223372036854775808
    failed=0
    for candidate in "$max.$max.$max" "$overflow.0.0" "0.$overflow.0" "0.0.$overflow" "01.15.0"; do
        for file in "${version_files[@]}"; do cp "$ROOT/$file" "$file"; done
        bump_status=0
        ./bump-version.sh "$candidate" > "$work/bump-log" 2>&1 || bump_status=$?
        if [[ "$candidate" == "$max.$max.$max" ]]; then
            expected=pass
            [[ "$bump_status" == 0 ]] || { cat "$work/bump-log" >&2; exit 1; }
        else
            expected=reject
            if [[ "$bump_status" != 2 ]]; then
                printf 'Version %s: expected bump exit 2, got %s\n' "$candidate" "$bump_status" >&2
                failed=1
            fi
            for file in "${version_files[@]}"; do
                if ! cmp -s "$ROOT/$file" "$file"; then
                    printf 'Version %s: rejected bump changed %s\n' "$candidate" "$file" >&2
                    failed=1
                fi
                # Check independently against synchronized but invalid metadata.
                sed "s/${version//./\\.}/$candidate/g" "$ROOT/$file" > "$file"
            done
        fi
        TAG_NAME="v$candidate"
        git add -- "${version_files[@]}"
        candidate_sha=$(printf '%s\n' "$candidate" | git commit-tree "$(git write-tree)" -p "$replacement")
        git update-ref HEAD "$candidate_sha"
        git tag "$TAG_NAME" "$candidate_sha"
        sync_status=0
        source_status=0
        : > "$GITHUB_OUTPUT"
        ./bump-version.sh --check > "$work/sync-log" 2>&1 || sync_status=$?
        EVENT_NAME=push EVENT_SHA="$candidate_sha" bash -e "$verify" > "$work/log" 2>&1 || source_status=$?
        if [[ "$expected" == pass ]]; then
            if [[ "$sync_status" == 0 && "$source_status" == 0 && $(<"$GITHUB_OUTPUT") == "sha=$candidate_sha" ]]; then
                continue
            fi
        elif [[ "$sync_status" != 0 && "$source_status" != 0 && ! -s "$GITHUB_OUTPUT" ]]; then
            continue
        fi
        printf 'Version %s: expected %s (sync exit %s, verification exit %s, output %s)\n' \
            "$candidate" "$expected" "$sync_status" "$source_status" "$(<"$GITHUB_OUTPUT")" >&2
        cat "$work/sync-log" "$work/log" >&2
        failed=1
    done
    [[ "$failed" == 0 ]] || exit 1
    printf 'Release source verification: 13 cases passed.\n'
}

# Each scheduled bump fixture starts with independent copies and fault injectors.
prepare_version_bump_fixture() {
    local version
    work="$tmp/bump"
    mkdir -p "$work"/{bin,docs,Sources/DoorayBoardCore}
    cd "$work"
    cp "$ROOT/"{bump-version.sh,build.sh} .
    # Call the system Ruby directly unless this scenario injects a rename fault.
    sed 's|/usr/bin/ruby|"${BUMP_RUBY:-/usr/bin/ruby}"|' "$ROOT/lifecycle-paths.sh" > lifecycle-paths.sh
    files=(README.md AGENTS.md docs/PARITY_MATRIX.md docs/USAGE.md Sources/DoorayBoardCore/DomainModels.swift)
    cp "$ROOT/"{README.md,AGENTS.md} .
    cp "$ROOT/docs/"{PARITY_MATRIX.md,USAGE.md} docs/
    cp "$ROOT/Sources/DoorayBoardCore/DomainModels.swift" Sources/DoorayBoardCore/
    version=$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "${files[4]}")
    candidate=98.7.6
    [[ "$version" != "$candidate" ]] || candidate=98.7.7
    export BUMP_FIXTURE="$work"
    cat > bin/sed <<'SH'
#!/bin/bash
set -eu
if [[ ${FAIL_BUMP_WRITE:-0} == 1 && $1 == -i ]]; then
    if [[ -e "$BUMP_FIXTURE/first-edit" ]]; then
        : > "$BUMP_FIXTURE/write-rejected"
        exit 47
    fi
    /usr/bin/sed "$@"
    : > "$BUMP_FIXTURE/first-edit"
    exit 0
fi
# Inject an editor save after staging, before the live README is published.
if [[ ${BUMP_EVENT:-} == concurrent-staging && ${!#} == */staged/README.md && $1 == -i ]]; then
    /usr/bin/sed "$@"
    printf '\n%s\n' "$BUMP_EDITOR_LINE" >> "$BUMP_FIXTURE/README.md"
    : > "$BUMP_FIXTURE/editor-saved"
    exit 0
fi
exec /usr/bin/sed "$@"
SH
    cat > bin/bump-ruby <<'SH'
#!/bin/bash
set -eu
editor_save() {
    cat "${1:-README.md}" > editor-replacement
    printf '\n%s\n' "$BUMP_EDITOR_LINE" >> editor-replacement
    cp editor-replacement editor-expected
    /bin/mv -fh editor-replacement README.md
    : > editor-saved
}
source=${@: -2:1}
destination=${!#}
[[ $PWD == "$BUMP_FIXTURE" && $source != /* && $destination != /* ]]
case "${BUMP_EVENT:-}:$source:$destination" in
    publish-race:README.md:*/displaced/README.md|rollback-race:README.md:*/staged/README.md)
        editor_save ;;
    publish-occupied:*/staged/README.md:README.md|rollback-occupied:*/displaced/README.md:README.md)
        [[ ! -e README.md && ! -L README.md ]]
        editor_save "${source%/*}/../original/README.md" ;;
    rollback-race:*/staged/AGENTS.md:AGENTS.md|rollback-occupied:*/staged/AGENTS.md:AGENTS.md)
        exit 49 ;;
    rollback-vacant:*/staged/AGENTS.md:AGENTS.md)
        grep -Fq "img.shields.io/badge/Release-v${BUMP_CANDIDATE}-blue" README.md
        rm README.md
        : > published-readme-removed
        exit 49 ;;
esac
if [[ $source == */staged/README.md && $destination == README.md ]]; then
    case "${BUMP_EVENT:-}" in
        fail)
            /usr/bin/ruby "$@"
            : > publish-rejected
            exit 48 ;;
        concurrent-rollback)
            /usr/bin/ruby "$@"
            printf '\n%s\n' "$BUMP_EDITOR_LINE" >> README.md
            : > editor-saved
            exit 48 ;;
        HUP|INT|TERM)
            /usr/bin/ruby "$@"
            # The fixture driver signals only the bump child it launched.
            printf 'ready\n' > ready
            read -r _ < resume
            exit 0 ;;
    esac
fi
exec /usr/bin/ruby "$@"
SH
    cat > bin/rm <<'SH'
#!/bin/bash
set -eu
if [[ ${FAIL_BUMP_CLEANUP:-0} == 1 && $# == 2 && $1 == -rf && $2 == ./.bump-version.???????? ]]; then
    [[ $PWD == "$BUMP_FIXTURE" && -d $2 ]] || exit 99
    printf '%s/%s\n' "$PWD" "${2#./}" > cleanup-attempted
    exit 50
fi
exec /bin/rm "$@"
SH
    chmod +x bin/{sed,bump-ruby,rm}
}

assert_bump_restored() {
    local scenario=$1 status=$2 file restored=0
    for file in "${files[@]}"; do
        if ! cmp -s "$ROOT/$file" "$file"; then
            printf 'Version bump (%s): expected %s unchanged; actual file differs (exit %s).\n' "$scenario" "$file" "$status" >&2
            restored=1
            cp "$ROOT/$file" "$file" || exit 1
        fi
    done
    return "$restored"
}

test_version_bump_cleanup() {
    local status=0 failed=0 phase cleanup_failure event ruby bump_path recovery file
    prepare_version_bump_fixture
    PATH="$work/bin:$PATH" FAIL_BUMP_WRITE=1 /bin/bash ./bump-version.sh "$candidate" > failed.log 2>&1 || status=$?
    if [[ ! -e write-rejected || "$status" == 0 ]]; then
        printf 'Version bump: expected injected failure and nonzero exit (actual exit %s).\n' "$status" >&2
        exit 1
    fi
    assert_bump_restored staging "$status" || failed=1
    status=0
    BUMP_RUBY="$work/bin/bump-ruby" BUMP_EVENT=fail /bin/bash ./bump-version.sh "$candidate" > publish.log 2>&1 || status=$?
    [[ -e publish-rejected && "$status" == 48 ]]
    assert_bump_restored publication "$status" || failed=1

    git init -q
    git add -- "${files[@]}"
    for phase in precommit postcommit normal; do
        status=0
        cleanup_failure=0 event= ruby= bump_path=$PATH
        case "$phase" in
            precommit) cleanup_failure=1 event=fail ruby="$work/bin/bump-ruby"; rm -f publish-rejected ;;
            postcommit) cleanup_failure=1 ;;
        esac
        if [[ "$cleanup_failure" == 1 ]]; then bump_path="$work/bin:$PATH"; fi
        PATH="$bump_path" FAIL_BUMP_CLEANUP="$cleanup_failure" BUMP_RUBY="$ruby" BUMP_EVENT="$event" \
            /bin/bash ./bump-version.sh "$candidate" > "$phase.out" 2> "$phase.err" || status=$?
        if [[ "$phase" == precommit ]]; then
            if [[ ! -f publish-rejected || "$status" != 48 ]] ||
                grep -Fq 'Version metadata synced' "$phase.out" || ! git diff --quiet -- "${files[@]}"; then
                printf 'Version bump (%s): expected rollback and original publication exit 48, got %s.\n' "$phase" "$status" >&2
                failed=1
            fi
        elif [[ "$status" != 0 ]] ||
            ! grep -Fxq "Version metadata synced at v${candidate}." "$phase.out" ||
            ! /bin/bash ./bump-version.sh --check-tag "v$candidate" >/dev/null; then
            printf 'Version bump (%s): expected success and synchronized versions, got exit %s.\n' "$phase" "$status" >&2
            failed=1
        fi
        if [[ "$cleanup_failure" == 1 ]]; then
            [[ -f cleanup-attempted ]] || { echo "Version bump ($phase): did not attempt cleanup." >&2; exit 1; }
            recovery=$(<cleanup-attempted)
            if ! grep -Fxq "Warning: Could not remove version transaction files at $recovery." "$phase.err"; then
                printf 'Version bump (%s): expected a cleanup warning with the recovery path.\n' "$phase" >&2
                failed=1
            fi
            for file in "${files[@]}"; do
                if ! cmp -s "$ROOT/$file" "$recovery/original/$file"; then
                    printf 'Version bump (%s): expected remaining original %s at the recovery path.\n' "$phase" "$file" >&2
                    failed=1
                fi
            done
            rm -f cleanup-attempted
            [[ "$recovery" == "$work"/.bump-version.???????? ]]
            /bin/rm -rf "$recovery"
        elif compgen -G '.bump-version.*' >/dev/null || [[ -s "$phase.err" ]]; then
            printf 'Version bump (%s): expected no transaction residue or cleanup warning.\n' "$phase" >&2
            failed=1
        fi
        for file in "${files[@]}"; do cp "$ROOT/$file" "$file"; done
    done
    [[ "$failed" == 0 ]]
}

# A failed version bump restores its own writes without overwriting other edits.
test_version_bump_races() {
    local status failed=0 file event ruby bump_path recovery
    prepare_version_bump_fixture

    export BUMP_EDITOR_LINE='Independent README edit from another process.'
    for event in concurrent-staging concurrent-rollback publish-race rollback-race publish-occupied rollback-occupied; do
        rm -f editor-saved
        status=0
        ruby="$work/bin/bump-ruby" bump_path=$PATH
        if [[ $event == concurrent-staging ]]; then ruby= bump_path="$work/bin:$PATH"; fi
        PATH="$bump_path" BUMP_RUBY="$ruby" BUMP_EVENT="$event" \
            /bin/bash ./bump-version.sh "$candidate" > "$event.log" 2>&1 || status=$?
        [[ -f editor-saved ]] || { cat "$event.log" >&2; exit 1; }
        if ! grep -Fxq "$BUMP_EDITOR_LINE" README.md; then
            printf 'Version bump (%s): expected the independent README edit; actual edit missing (exit %s).\n' "$event" "$status" >&2
            failed=1
        fi
        if [[ "$event" == *-race || "$event" == *-occupied ]] && ! cmp -s editor-expected README.md; then
            printf 'Version bump (%s): expected exact contents of the atomic editor save.\n' "$event" >&2
            failed=1
        fi
        if [[ "$status" == 0 ]]; then
            printf 'Version bump (%s): expected a conflict, not success.\n' "$event" >&2
            failed=1
        fi
        for file in "${files[@]:1}"; do
            if ! cmp -s "$ROOT/$file" "$file"; then
                printf 'Version bump (%s): unrelated version file %s was not restored.\n' "$event" "$file" >&2
                failed=1
                cp "$ROOT/$file" "$file"
            fi
        done
        if [[ "$event" == concurrent-rollback || "$event" == rollback-race || "$event" == *-occupied ]]; then
            recovery=$(sed -n 's/^Error: Remaining version backups are in \(.*\)\.$/\1/p' "$event.log")
            if [[ -z "$recovery" ]] || ! cmp -s "$ROOT/README.md" "$recovery/README.md"; then
                printf 'Version bump (%s): expected a reported recovery directory with the original README.\n' "$event" >&2
                failed=1
            fi
            if [[ "$event" == *-occupied ]] && ! cmp -s "$ROOT/README.md" "$recovery/../displaced/README.md"; then
                printf 'Version bump (%s): expected the actual displaced README to be available for recovery.\n' "$event" >&2
                failed=1
            fi
        fi
        cp "$ROOT/README.md" README.md
    done
    [[ "$failed" == 0 ]]
}

test_version_bump_rollback() {
    local status=0 failed=0 signal
    prepare_version_bump_fixture

    BUMP_RUBY="$work/bin/bump-ruby" BUMP_EVENT=rollback-vacant BUMP_CANDIDATE="$candidate" \
        /bin/bash ./bump-version.sh "$candidate" > rollback-vacant.log 2>&1 || status=$?
    [[ -f published-readme-removed ]] || { cat rollback-vacant.log >&2; exit 1; }
    if [[ "$status" != 49 ]]; then
        printf 'Version bump (rollback-vacant): expected the original publication failure (49), got %s.\n' "$status" >&2
        failed=1
    fi
    assert_bump_restored rollback-vacant "$status" || failed=1

    rm README.md
    status=0
    /bin/bash ./bump-version.sh "$candidate" > originally-absent.log 2>&1 || status=$?
    if [[ "$status" == 0 || -e README.md || -L README.md ]] ||
        ! grep -Fq 'Expected a regular version file at README.md.' originally-absent.log; then
        printf 'Version bump (originally-absent): expected missing README to remain absent (exit %s).\n' "$status" >&2
        failed=1
    fi
    cp "$ROOT/README.md" README.md
    assert_bump_restored originally-absent "$status" || failed=1

    mkfifo ready resume
    for signal in HUP INT TERM; do
        status=0
        BUMP_RUBY="$work/bin/bump-ruby" BUMP_EVENT="$signal" /usr/bin/perl -e '
            use strict;
            use warnings;
            my ($pid, $finished);
            local $SIG{ALRM} = sub { die "Timed out waiting for the version bump fixture\n" };
            local $SIG{CHLD} = sub {
                local $?;
                $finished = $? if waitpid($pid, 1) == $pid;
                die "Version bump exited before reaching the signal fixture\n" if defined $finished && !-e "signalled";
            };
            alarm 5;
            $pid = fork // die $!;
            if (!$pid) {
                $SIG{$_} = "DEFAULT" for qw(HUP INT TERM);
                exec "/bin/bash", "./bump-version.sh", @ARGV or die $!;
            }
            open my $ready, "<", "ready" or die $!;
            die "Missing readiness marker\n" unless <$ready> eq "ready\n";
            open my $marker, ">", "signalled" or die $!;
            close $marker or die $!;
            kill $ENV{BUMP_EVENT}, $pid or die $!;
            open my $resume, ">", "resume" or die $!;
            print {$resume} "resume\n";
            close $resume or die $!;
            if (!defined $finished) {
                waitpid($pid, 0);
                $finished //= $?;
            }
            exit($finished & 127 ? 128 + ($finished & 127) : $finished >> 8);
        ' "$candidate" > signal.log 2>&1 || status=$?
        [[ -e signalled ]] || { cat signal.log >&2; exit 1; }
        case "$signal:$status" in
            HUP:129|INT:130|TERM:143) ;;
            *) printf 'Version bump (%s): unexpected exit %s.\n' "$signal" "$status" >&2; failed=1 ;;
        esac
        rm signalled
        assert_bump_restored "$signal" "$status" || failed=1
    done
    /bin/bash ./bump-version.sh "$candidate" > control.log 2>&1
    /bin/bash ./bump-version.sh --check >> control.log 2>&1
    [[ $(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "${files[4]}") == "$candidate" ]]
    printf 'Version bump control: all version sources agree after a successful bump.\n'
    [[ "$failed" == 0 ]]
}

# Exercise signer setup using synthetic certificate identifiers only.
test_signing_verification() {
    work="$tmp/signing-verification"
    export HOME="$work/home" TMPDIR="$work" SIGN_IDENTITY='Fixture QA-1.2_Name'
    export SIGNING_FIXTURE="$work"
    export KEYED_FINGERPRINT=1010101010101010101010101010101010101010
    export KEYLESS_FINGERPRINT=2020202020202020202020202020202020202020
    mkdir -p "$work/bin" "$HOME/Library/Keychains"
    sed 's|/usr/bin/openssl|${SIGNING_FIXTURE}/bin/openssl|g' "$ROOT/setup-signing-cert.sh" > "$work/setup.sh"
    cat > "$work/bin/mktemp" <<'SH'
#!/bin/bash
set -eu
echo 'mktemp' >> "$SIGNING_FIXTURE/operations"
[[ $# == 1 && $1 == -d ]] || exit 99
exec /usr/bin/mktemp -d "$SIGNING_FIXTURE/setup.XXXXXXXX"
SH
    cat > "$work/bin/openssl" <<'SH'
#!/bin/bash
set -eu
printf 'openssl %s\n' "$1" >> "$SIGNING_FIXTURE/operations"
case "$1" in
    rand) echo fixture ;;
    version) echo "${OPENSSL_MOCK_VERSION:-Fixture SSL}" ;;
    req|pkcs12)
        if [[ $1 == pkcs12 ]]; then
            for arg in "$@"; do
                if [[ $arg == -legacy ]]; then
                    printf 'pkcs12-legacy\n' >> "$SIGNING_FIXTURE/operations"
                fi
            done
        fi
        while [[ $# -gt 1 ]]; do
            if [[ $1 == -out ]]; then
                [[ $2 == "$SIGNING_FIXTURE/"* ]] || exit 99
                : > "$2"
                exit 0
            fi
            shift
        done
        exit 99 ;;
    x509)
        case "$*" in
            "x509 -checkend 0 -noout -in $SIGNING_FIXTURE/"*) check=expiry ;;
            "x509 -noout -sha1 -fingerprint -in $SIGNING_FIXTURE/"*) check=fingerprint ;;
            *) exit 99 ;;
        esac
        marker=$(sed -n '2p' "${!#}")
        case "$marker" in
            keyed) hash=$KEYED_FINGERPRINT ;;
            keyless) hash=$KEYLESS_FINGERPRINT ;;
            *) exit 99 ;;
        esac
        if [[ $check == fingerprint ]]; then
            printf 'SHA1 Fingerprint=%s\n' "$(printf '%s' "$hash" | sed 's/../&:/g; s/:$//')"
        else
            [[ ${RECOVER_SIGNER:-} != expired || $marker != keyed ]]
        fi ;;
    *) exit 99 ;;
esac
SH
    cat > "$work/bin/security" <<'SH'
#!/bin/bash
set -eu
printf 'security %s\n' "$1" >> "$SIGNING_FIXTURE/operations"
if [[ -n ${RECOVER_SIGNER:-} ]]; then
    keychain="$HOME/Library/Keychains/login.keychain-db"
    certificate() {
        printf '%s\n' '-----BEGIN CERTIFICATE-----' "$1" '-----END CERTIFICATE-----'
    }
    case "$*" in
        "find-identity -v -p codesigning $keychain")
            if [[ -f "$SIGNING_FIXTURE/trusted" && $(<"$SIGNING_FIXTURE/trusted") == keyed ]]; then
                printf '  1) %s "%s"\n     1 valid identities found\n' "$KEYED_FINGERPRINT" "$SIGN_IDENTITY"
            else
                printf '     0 valid identities found\n'
            fi ;;
        "find-identity -p codesigning $keychain")
            printf '  Matching identities\n  1) %s "%s" (CSSMERR_TP_NOT_TRUSTED)\n' \
                "$KEYED_FINGERPRINT" "$SIGN_IDENTITY"
            printf '     1 identities found\n\n  Valid identities only\n     0 valid identities found\n' ;;
        "find-certificate -c $SIGN_IDENTITY -p $keychain"|"find-certificate -a -c $SIGN_IDENTITY -p $keychain")
            if [[ $RECOVER_SIGNER == identity-first ]]; then
                certificate keyed
                [[ $2 != -a ]] || certificate keyless
            else
                certificate keyless
                [[ $2 != -a ]] || certificate keyed
            fi ;;
        "add-trusted-cert -p codeSign -k $keychain $SIGNING_FIXTURE/"*)
            sed -n '2p' "${!#}" > "$SIGNING_FIXTURE/trusted" ;;
        *) exit 99 ;;
    esac
    exit 0
fi
case "$1" in
    find-identity)
        if [[ -e "$SIGNING_FIXTURE/trusted" ]]; then
            touch "$SIGNING_FIXTURE/verified"
            if [[ "$VALID_IDENTITY" != 0 ]]; then printf '1) %s "%s"\n' "$KEYED_FINGERPRINT" "$SIGN_IDENTITY"; fi
            if [[ "$VALID_IDENTITY" == error ]]; then exit 12; fi
        fi ;;
    find-certificate) exit 44 ;;
    import) [[ -f $2 ]]; touch "$SIGNING_FIXTURE/imported" ;;
    add-trusted-cert)
        [[ -e "$SIGNING_FIXTURE/imported" && -f ${!#} ]]
        touch "$SIGNING_FIXTURE/trusted" ;;
    *) exit 99 ;;
esac
SH
    chmod +x "$work/bin/"{mktemp,openssl,security}
    export PATH="$work/bin:/usr/bin:/bin"

    failed=0
    for invalid_name in 'Fixture # QA' ' Fixture Signer' 'Fixture Signer ' \
        'Fixture "Signer"' 'Fixture \ Signer' 'Fixture $Signer' $'Fixture\nSigner' '-'; do
        status=0
        : > "$work/operations"
        SIGN_IDENTITY="$invalid_name" VALID_IDENTITY=1 /bin/bash "$work/setup.sh" > "$work/invalid-name.log" 2>&1 || status=$?
        if [[ "$status" != 1 || -s "$work/operations" ]] ||
           ! grep -Fq 'Error: Invalid SIGN_IDENTITY' "$work/invalid-name.log"; then
            printf 'Signing name (%q): expected rejection before tool calls (exit %s).\n' "$invalid_name" "$status" >&2
            cat "$work/operations" >&2
            failed=1
        fi
        rm -f "$work/"{imported,trusted,verified}
    done
    for verification in 0 error; do
        status=0
        VALID_IDENTITY="$verification" /bin/bash "$work/setup.sh" > "$work/failed.log" 2>&1 || status=$?
        [[ -e "$work/verified" ]]
        if [[ "$status" == 0 ]] || grep -q '^Done\.' "$work/failed.log" ||
            ! grep -Fq 'not registered as a valid codesigning identity' "$work/failed.log"; then
            printf 'Signing setup (%s): expected verification failure without completion (exit %s).\n' \
                "$verification" "$status" >&2
            cat "$work/failed.log" >&2
            failed=1
        fi
        rm "$work/"{imported,trusted,verified}
    done
    VALID_IDENTITY=1 /bin/bash "$work/setup.sh" > "$work/control.log" 2>&1
    [[ -e "$work/verified" ]]
    grep -q '^Done\.' "$work/control.log"
    grep -Fq "\"$SIGN_IDENTITY\"" "$work/control.log"
    printf 'Signing control: verified fake identity exits successfully.\n'
    rm "$work/"{imported,trusted,verified}

    for recovery in identity-first keyless-first expired; do
        status=0
        RECOVER_SIGNER="$recovery" /bin/bash "$work/setup.sh" > "$work/recovery.log" 2>&1 || status=$?
        trusted=none
        if [[ -f "$work/trusted" ]]; then trusted=$(<"$work/trusted"); fi
        if [[ $recovery == expired ]]; then
            if [[ $status != 1 || $trusted != none ]] ||
               ! grep -Fq "Existing certificate '$SIGN_IDENTITY' in $HOME/Library/Keychains/login.keychain-db is expired." \
                   "$work/recovery.log"; then
                printf 'Signing recovery (%s): expected expiration without adding trust (exit %s, trusted %s).\n' \
                    "$recovery" "$status" "$trusted" >&2
                cat "$work/recovery.log" >&2
                failed=1
            else
                printf 'Signing recovery (%s): refused to trust expired keyed identity.\n' "$recovery"
            fi
        elif [[ $status != 0 || $trusted != keyed ]]; then
            printf 'Signing recovery (%s): expected success trusting only the keyed certificate (exit %s, trusted %s).\n' \
                "$recovery" "$status" "$trusted" >&2
            cat "$work/recovery.log" >&2
            failed=1
        else
            printf 'Signing recovery (%s): trusted only the keyed identity.\n' "$recovery"
        fi
        rm -f "$work/trusted"
    done
    : > "$SIGNING_FIXTURE/operations"
    OPENSSL_MOCK_VERSION='OpenSSL 10.0.0 1 Jan 2030' VALID_IDENTITY=1 /bin/bash "$work/setup.sh" > "$work/openssl10.log" 2>&1
    if ! grep -Fxq 'pkcs12-legacy' "$SIGNING_FIXTURE/operations"; then
        printf 'Expected OpenSSL 10.x to pass -legacy to pkcs12 export.\n' >&2
        cat "$SIGNING_FIXTURE/operations" >&2
        failed=1
    fi
    rm -f "$work/"{imported,trusted,verified}
    [[ "$failed" == 0 ]]
}

test_dmg_and_guide() {
    # Verification reads the guide generated by the DMG fixture.
    (test_dmg_publication)
    test_release_artifact
}

# Publication tests run the workflow shell; no GitHub account or network is used.
test_release_publication() (
    set -euo pipefail
    work="$tmp/release-publication"
    mkdir -p "$work"/{bin,dist}
    (
        cd "$work"
        cp "$ROOT/test.sh" .
        printf 'echo lifecycle >> calls\nexit "$LIFECYCLE_RESULT"\n' > test-lifecycle.sh
        printf 'echo "$1" >> calls\n' > test-checks.sh
        cat > bin/swift <<'SH'
#!/bin/bash
echo "$DOORAY_BOARD_TEST_SHARD" >> calls
echo "Test run with ${SWIFT_TESTS:-1} test passed"
if [[ $DOORAY_BOARD_TEST_SHARD == DoorayBoardUITests ]]; then
    echo "Executed ${XCTESTS:-1} test, with 0 failures"
fi
exit "$SWIFT_RESULT"
SH
        chmod +x bin/swift
        export PATH="$work/bin:$PATH"
        for pair in 0:0 0:23 17:0 17:23; do
            : > calls
            status=0
            SWIFT_RESULT=${pair%:*} LIFECYCLE_RESULT=${pair#*:} \
                /bin/bash test.sh DoorayBoardCoreTests --with-lifecycle install > pair.log 2>&1 || status=$?
            expected=${pair%:*}
            if [[ $expected == 0 ]]; then expected=${pair#*:}; fi
            if [[ $status != "$expected" ]] || ! grep -Fxq lifecycle calls || ! grep -Fxq DoorayBoardCoreTests calls; then
                cat pair.log >&2
                echo "Paired job did not run both checks with the expected exit for $pair: $status" >&2
                exit 1
            fi
        done
        echo 'Paired CI failure propagation: 4 cases passed.'

        for target in DoorayBoardCoreTests DoorayBoardAdaptersTests DoorayBoardUITests; do
            : > calls
            SWIFT_RESULT=0 /bin/bash test.sh --swift-only "$target" > swift-only.log 2>&1
            [[ $(<calls) == "$target" ]]
        done
        for counts in 0:1 1:0; do
            status=0
            SWIFT_RESULT=0 SWIFT_TESTS=${counts%:*} XCTESTS=${counts#*:} \
                /bin/bash test.sh --swift-only DoorayBoardUITests > swift-only.log 2>&1 || status=$?
            [[ $status == 1 ]]
            grep -Fq 'did not run tests in all expected test runners' swift-only.log
        done
        echo 'Swift-only targets and empty-run rejection: 5 cases passed.'
    )
    (
        cd "$work"
        mkdir -p unit-runner/Tests/Fixtures unit-results
        cp "$ROOT/test-lifecycle.sh" unit-runner/
        printf 'echo cli-fixture-failed >&2\nexit 23\n' > unit-runner/Tests/test-cli-diagnostics.sh
        printf 'echo updater-fixture-completed\n' > unit-runner/Tests/Fixtures/test-updater-bundle-version.sh
        export LIFECYCLE_RESULTS="$work/unit-results" LIFECYCLE_JOBS=1
        for invalid in '' ,cli cli, cli,,updater cli,cli unknown $'cli\nupdater'; do
            status=0
            /bin/bash unit-runner/test-lifecycle.sh --units "$invalid" > units.log 2>&1 || status=$?
            [[ $status == 2 ]]
        done
        for group in install other distribution; do
            status=0
            /bin/bash unit-runner/test-lifecycle.sh --group "$group" --units '' > units.log 2>&1 || status=$?
            [[ $status == 2 ]]
        done
        printf '99\n' > unit-results/cli.ms
        status=0
        /bin/bash unit-runner/test-lifecycle.sh --units cli,updater > units.log 2>&1 || status=$?
        [[ $status == 23 && ! -e unit-results/cli.ms ]]
        grep -Fxq cli-fixture-failed units.log
        grep -Fxq updater-fixture-completed units.log
        [[ $(printf '%s\n' unit-results/*) == unit-results/updater.ms ]]
        grep -Eq '^[0-9]+$' unit-results/updater.ms
        echo 'Lifecycle selection: 10 invalid selections and isolated failure reporting passed.'
    )
    extract_step() {
        awk -v step_name="      - name: $1" '
            $0 == step_name { step=1; next }
            step && /^        run: \|$/ { body=1; next }
            body && /^          / { print substr($0, 11); next }
            body && /^$/ { print; next }
            body { exit }
        ' "$ROOT/.github/workflows/release.yml"
    }
    (
        cd "$work"
        /usr/bin/ruby -ryaml -e 'puts YAML.load_file(ARGV[0]).fetch("jobs").fetch("build").fetch("steps").find { |s| s["id"] == "previous" }.fetch("run")' \
            "$ROOT/.github/workflows/validation.yml" > previous.sh
        export GITHUB_OUTPUT="$work/previous-output" GITHUB_REPOSITORY=fixture/repo REPO_ID=10
        export BEFORE=1111111111111111111111111111111111111111 ARCH=arm64 KEY=fixture PATH="$work/bin:$PATH"
        cat > bin/gh <<'SH'
#!/bin/bash
set -eu
case "$2" in
    */workflows/ci.yml/runs*)
        jq -n --arg sha "$BEFORE" --arg scenario "$scenario" '
          {workflow_runs:[{id:42,run_attempt:2,event:"push",path:".github/workflows/ci.yml",head_sha:$sha,
             repository:{id:10},head_repository:{id:10},head_branch:"main",status:"completed",conclusion:"success"}]}
          | if $scenario=="fork" then .workflow_runs[0].head_repository.id=11
            elif $scenario=="failure" then .workflow_runs[0].conclusion="failure"
            elif $scenario=="wrong-parent" then .workflow_runs[0].head_sha="other"
            elif $scenario=="pr" then .workflow_runs[0].event="pull_request"
            elif $scenario=="no-attempt" then del(.workflow_runs[0].run_attempt) else . end' ;;
    */runs/42/artifacts*)
        [[ $2 == *"?name=slice-$BEFORE-2-$ARCH-$KEY" ]] || exit 99
        jq -n --arg name "slice-$BEFORE-2-$ARCH-$KEY" --arg scenario "$scenario" --arg sha "$BEFORE" '
          {total_count:1,artifacts:[{name:$name,id:99,expired:false,digest:("sha256:"+("a"*64)),
            workflow_run:{id:42,head_sha:$sha,head_branch:"main",head_repository_id:10,repository_id:10}}]}
          | if $scenario=="expired" then .artifacts[0].expired=true
            elif $scenario=="changed-input" then .artifacts[0].name="other"
            elif $scenario=="old-name" then .artifacts[0].name=($name | sub("-2-"; "-"))
            elif $scenario=="wrong-id" then .artifacts[0].workflow_run.id=41 else . end' ;;
    *) exit 99 ;;
esac
SH
        chmod +x bin/gh
        for scenario in exact fork failure wrong-parent pr expired changed-input wrong-id no-attempt old-name; do
            : > "$GITHUB_OUTPUT"
            scenario="$scenario" /bin/bash previous.sh
            if [[ "$scenario" == exact ]]; then
                [[ $(<"$GITHUB_OUTPUT") == $'run=42\nartifact=99' ]]
            else
                [[ ! -s "$GITHUB_OUTPUT" ]]
            fi
        done
        echo 'Compiled slice provenance: 10 cases passed.'
    )
    PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$ROOT/ci" python3 -m unittest test_trust.ReleaseEvidenceTests
    extract_step 'Verify tag and downloaded package' > "$work/verify.sh"
    extract_step 'Upload GitHub Release assets' > "$work/publish.sh"
    extract_step 'Check Universal DMG size and checksum' > "$work/rehearse.sh"
    [[ -s "$work/rehearse.sh" ]] || exit 1
    [[ -s "$work/verify.sh" && -s "$work/publish.sh" ]] || { echo 'Release publication shell steps missing' >&2; exit 1; }
    /usr/bin/ruby -ryaml - "$ROOT/.github/workflows" <<'RUBY'
def jobs(name)
  YAML.load_file(File.join(ARGV.fetch(0), "#{name}.yml")).fetch("jobs")
end
release = jobs("release")
checks = jobs("validation")
[release, jobs("ci")].each do |workflow|
  abort "Checks must use the same workflow" unless workflow.fetch("validation")["uses"] == "./.github/workflows/validation.yml"
end
def expression(value)
  value.to_s.sub(/\A\s*\$\{\{\s*/, "").sub(/\s*\}\}\s*\z/, "").split.join(" ")
end
documentation = checks.fetch("documentation")
abort "Optional documentation job" if documentation["continue-on-error"] || documentation["if"]
abort "Missing required documentation checks" unless documentation.fetch("steps").any? do |step|
  run = step["run"].to_s
  run.include?("python3 ci/impact.py checks") && run.include?("./test-docs.sh") && !step["continue-on-error"] && !step["if"]
end
swift = checks.fetch("swift")
matrix = swift.fetch("strategy").fetch("matrix").fetch("include")
expected = [%w[adapters DoorayBoardAdaptersTests], %w[core DoorayBoardCoreTests], %w[ui DoorayBoardUITests]]
abort "Missing Swift lanes" unless matrix.map { |m| m.values_at("lane", "target") }.sort == expected
abort "Swift lanes only skip when macOS isn't required" unless !swift["continue-on-error"] &&
  expression(swift["if"]) == "needs.documentation.outputs.macos == 'true'"
steps = swift.fetch("steps")
units = steps.find { |s| s["name"] == "Run units" }
abort "Missing required unit execution step" unless units && !units["continue-on-error"] &&
  expression(units["if"]) == "needs.documentation.outputs.legacy != 'true'" &&
  units.fetch("run").include?('python3 ci/impact.py run --lane "$LANE"')
legacy = steps.find { |s| s["name"] == "Validate legacy tag" }
abort "Legacy tags must run both full test scripts" unless legacy && !legacy["continue-on-error"] &&
  expression(legacy["if"]) == "needs.documentation.outputs.legacy == 'true'" &&
  legacy.fetch("run").include?("core) ./test.sh ;;") &&
  legacy.fetch("run").include?("adapters) ./test-lifecycle.sh ;;")
native = steps.find { |s| s["run"] == "swift build -c release -Xswiftc -warnings-as-errors" }
abort "Missing native release build on the UI lane" unless native && !native["continue-on-error"] &&
  expression(native["if"]) == "needs.documentation.outputs.package == 'native' && matrix.lane == 'ui'"
abort "Missing package build" unless checks.fetch("package")["needs"] == "build" &&
  expression(checks.fetch("build")["if"]) == "needs.documentation.outputs.package == 'universal'"
collect = checks.fetch("collect")
abort "Collect must check all job results even after a failure" unless !collect["continue-on-error"] &&
  collect.fetch("needs").sort == %w[build documentation package swift] && expression(collect["if"]) == "always()"
result = collect.fetch("steps").find { |s| s["id"] == "results" }
abort "Modern validation must collect unit results" unless result && !result["continue-on-error"] &&
  expression(result["if"]) == "needs.documentation.outputs.legacy != 'true'" &&
  result.fetch("run").include?("python3 ci/impact.py collect")
proof = collect.fetch("steps").find { |s| s["name"] == "Full validation proof" }
abort "Missing full Universal validation proof" unless proof && !proof["continue-on-error"] &&
  expression(proof["if"]) == "steps.results.outputs.coverage == 'full' && needs.documentation.outputs.package == 'universal'" &&
  proof.fetch("run").include?("python3 ci/impact.py proof")
fallback = release.fetch("validation").fetch("with")
abort "Wrong fallback source or coverage" unless fallback["sha"] == '${{ needs.verify.outputs.sha }}' &&
  fallback["mode"] == "full" && fallback["make_dmg"] == true
verified =
  "needs.verify.result == 'success' && " \
  "((needs.validation.result == 'success' && needs.validation.outputs.coverage == 'full' && " \
  "needs.validation.outputs.artifact_id != '') || " \
  "(needs.validation.result == 'skipped' && needs.verify.outputs.ci_run != '' && " \
  "needs.verify.outputs.artifact_id != ''))"
events = {"publish"=>"(github.event_name == 'push' || github.event.inputs.dry_run == 'false')",
          "rehearse"=>"inputs.dry_run"}
%w[publish rehearse].each do |name|
  job = release.fetch(name)
  abort "Release must await verification" unless job.fetch("needs").sort == %w[validation verify]
  abort "Release must reject unverified or partial validation" unless
    expression(job.fetch("if")) == "!cancelled() && #{events.fetch(name)} && #{verified}"
end
abort "Rehearsal must be read-only" unless
  release.select { |_, job| job.dig("permissions", "contents") == "write" }.keys == ["publish"]
RUBY

    cd "$work"
    export TAG_NAME=v1.2.3 EXPECTED_SHA=1111111111111111111111111111111111111111
    export MOVED_SHA=2222222222222222222222222222222222222222
    export ANNOTATED_SHA=3333333333333333333333333333333333333333
    export GH_REPO=fixture/release TMPDIR="$work"
    export dmg="DoorayBoard-${TAG_NAME#v}-universal.dmg"
    mkdir remote
    printf 'synthetic release image\n' > "dist/$dmg"
    (cd dist && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    export original_digest
    original_digest=$(shasum -a 256 "dist/$dmg" | cut -d ' ' -f 1)
    (
        cd dist
        /bin/bash ../rehearse.sh
        printf 'changed\n' >> "$dmg"
        if /bin/bash ../rehearse.sh > /dev/null 2>&1; then exit 1; fi
        printf 'synthetic release image\n' > "$dmg"
    )
    jq -n --arg tag "$TAG_NAME" --arg sha "$EXPECTED_SHA" --arg digest "$original_digest" '
        {id: 42, tag_name: $tag, target_commitish: $sha, draft: true, prerelease: false,
         author: {login: "github-actions[bot]"},
         body: ("<!-- dooray-board-release-v1 " + $tag + " " + $sha + " " + $digest + " -->\n\nFixture notes")}
    ' > owned.json
    cat > bin/git <<'SH'
#!/bin/bash
set -eu
[[ $# == 2 && $1 == rev-parse && $2 == HEAD ]] || exit 1
echo "$EXPECTED_SHA"
SH
    cat > bin/gh <<'SH'
#!/bin/bash
set -euo pipefail
release="repos/$GH_REPO/releases"
state=remote/release.json
case "$1 $2" in
    "api repos/{owner}/{repo}/git/ref/tags/$TAG_NAME")
        [[ $# == 6 && $3 == --method && $4 == GET && $5 == --jq ]] || exit 1
        if [[ $CASE == missing ]]; then exit 1; fi
        if [[ $CASE == annotated || $CASE == moved-during-peel ]]; then
            if [[ $CASE == moved-during-peel && -f peeled ]]; then
                echo "commit $MOVED_SHA"
            else
                echo "tag $ANNOTATED_SHA"
            fi
        elif [[ $CASE == moved-create || $CASE == moved-existing ]] ||
             { [[ $CASE == moved-after-upload ]] && grep -q '^upload ' mutations; } ||
             { [[ $CASE == moved-during-publish ]] && grep -q '^publish' mutations; } ||
             { [[ $CASE == starter-moved-tag && -e remote/assets-read ]]; }; then
            echo "commit $MOVED_SHA"
        else
            echo "commit $EXPECTED_SHA"
        fi
        ;;
    "api repos/{owner}/{repo}/git/tags/$ANNOTATED_SHA")
        [[ $# == 6 && $3 == --method && $4 == GET && $5 == --jq ]] || exit 1
        touch peeled
        echo "commit $EXPECTED_SHA"
        ;;
    "api $release?per_page=100")
        [[ $# == 4 && $3 == --paginate && $4 == --slurp ]] || exit 1
        if [[ $CASE == lookup-error ]]; then printf '[[]]\n'; exit 1; fi
        if [[ $CASE == latest-lookup-error && -e remote/assets-read ]]; then
            echo 'fixture: final release list lookup failed' >&2
            exit 1
        fi
        if [[ $CASE == concurrent-publish && -e remote/concurrent ]]; then
            jq -s '[.[0:1], .[1:]]' "$state" remote/concurrent
            exit 0
        fi
        if [[ $CASE == malformed-list ]]; then printf '[{}]\n'; exit 0; fi
        # GitHub can leave a release out of the list right after creating it.
        if [[ $CASE == stale-list ]] && grep -q '^create' mutations; then printf '[[]]\n'; exit 0; fi
        if [[ $CASE == duplicate ]]; then jq -s 'map([.])' "$state" "$state"
        elif [[ -f remote/latest && -f "$state" ]]; then
            jq -s '[[.[0]], [.[1]]]' "$state" remote/latest
        elif [[ -f "$state" ]]; then jq -s '[[], .]' "$state"
        else printf '[[]]\n'; fi
        ;;
    "api $release/42/assets?per_page=100")
        [[ $# == 4 && $3 == --paginate && $4 == --slurp && -f "$state" ]] || exit 1
        touch remote/assets-read
        (
            for name in "$dmg" SHA256SUMS.txt extra; do
                [[ -f remote/$name ]] || continue
                digest=$(shasum -a 256 "remote/$name" | cut -d ' ' -f 1)
                asset_state=uploaded
                if [[ $CASE == starter-checksum && $name == SHA256SUMS.txt ||
                      $CASE == starter* && $CASE != starter-checksum && $name == "$dmg" ]]; then
                    asset_state=starter
                fi
                size=$(wc -c < "remote/$name")
                jq -n --arg name "$name" --arg digest "sha256:$digest" --arg state "$asset_state" \
                    --argjson size "$size" --arg scenario "$CASE" \
                    '{name:$name, state:$state, size:$size}
                     | .digest = (if $scenario == "missing-digest" then null else $digest end)'
            done
        ) | jq -s '[.]'
        ;;
    "api https://uploads.github.com/$release/42/assets?name=$dmg"|"api https://uploads.github.com/$release/42/assets?name=SHA256SUMS.txt")
        [[ $# == 8 && $3 == --method && $4 == POST && $5 == --header &&
            $6 == 'Content-Type: application/octet-stream' && $7 == --input ]] || exit 1
        name=${2##*=}
        jq -e '.draft' "$state" >/dev/null
        printf 'upload %s\n' "$name" >> mutations
        [[ ! -e remote/$name ]] || exit 1
        if [[ $CASE == fail-checksum-upload && $name == SHA256SUMS.txt ]]; then
            echo 'fixture: checksum upload failed' >&2
            exit 1
        fi
        cp "$8" "remote/$name"
        ;;
    "api $release/42")
        if [[ $# == 2 ]]; then
            if [[ $CASE == changed-owner || $CASE == starter-changed-owner ]]; then jq '.author.login = "other-bot"' "$state"
            else cat "$state"; fi
        else
            [[ $3 == --method && $4 == PATCH ]] || exit 1
            jq -e '.draft' "$state" >/dev/null
            if [[ $# == 6 && $5 == -f && $6 == body=* ]]; then
                printf 'rebind\n' >> mutations
                [[ ! -e "remote/$dmg" && ! -e remote/SHA256SUMS.txt ]] || exit 1
                jq --arg body "${6#body=}" '.body = $body' "$state" > remote/edit.json
            else
                [[ $5 == -F && $6 == draft=false ]] || exit 1
                # Omitted make_latest uses GitHub's documented "true" default.
                latest=true
                if [[ $# == 8 && $7 == -f && $8 == make_latest=* ]]; then
                    latest=${8#make_latest=}
                elif [[ $# != 6 ]]; then
                    exit 1
                fi
                if [[ $CASE == concurrent-publish ]]; then
                    jq -n '{id:43, tag_name:"v1.10.0", draft:false, prerelease:false}' > remote/concurrent
                fi
                printf 'publish\n' >> mutations
                if [[ $CASE == still-draft ]]; then cat "$state"; exit 0; fi
                jq '.draft = false' "$state" > remote/edit.json
                case "$latest" in
                    false) ;;
                    # Do not assume GitHub's date-and-version "legacy" mode
                    # must preserve the current latest when the two conflict.
                    legacy|true) cp remote/edit.json remote/latest ;;
                    *) exit 1 ;;
                esac
            fi
            mv remote/edit.json "$state"
            cat "$state"
        fi
        ;;
    "api $release")
        [[ $# == 6 && $3 == --method && $4 == POST && $5 == --input && $6 == - && ! -e "$state" ]] || exit 1
        request=$(cat)
        jq -e --arg tag "$TAG_NAME" --arg sha "$EXPECTED_SHA" '
            .tag_name == $tag and .target_commitish == $sha and .name == "DoorayBoard \($tag)" and
            .draft == true and .prerelease == false' <<< "$request" >/dev/null || exit 1
        echo create >> mutations
        jq --argjson request "$request" '.body = $request.body' owned.json > "$state"
        case $CASE in
            create-empty) exit 0 ;;
            create-no-id) jq 'del(.id)' "$state" ;;
            create-other-tag) jq '.tag_name = "v4.5.6"' "$state" ;;
            create-published) jq '.draft = false' "$state" ;;
            create-foreign) jq '.author.login = "other-bot"' "$state" ;;
            *) cat "$state" ;;
        esac
        ;;
    *) printf 'Unexpected gh call: %s %s\n' "$1" "$2" >&2; exit 99 ;;
esac
SH
    chmod +x bin/*
    export PATH="$work/bin:$PATH"

    seed_release() {
        rm -f remote/* peeled
        case "$1" in
            absent) ;;
            owned) cp owned.json remote/release.json ;;
            foreign) jq '.body = "A hand-written draft"' owned.json > remote/release.json ;;
            foreign-author) jq '.author.login = "maintainer"' owned.json > remote/release.json ;;
            old-target) jq --arg sha "$MOVED_SHA" '.target_commitish = $sha' owned.json > remote/release.json ;;
            published)
                jq '.draft = false | .body = "Published notes must not change"' owned.json > remote/release.json
                cp "dist/$dmg" dist/SHA256SUMS.txt remote/
                ;;
        esac
    }
    publish_case() {
        local outcome=0
        : > mutations
        /bin/bash -eo pipefail verify.sh > "$work/log" 2>&1
        CASE="$1" /bin/bash -eo pipefail publish.sh >> "$work/log" 2>&1 || outcome=$?
        if [[ -z "$2" ]]; then
            if [[ "$outcome" == 0 && $(<mutations) == "$3" ]]; then return; fi
        elif [[ "$outcome" != 0 && $(<mutations) == "$3" ]] &&
             { [[ "$2" == '-' ]] || grep -Fq "$2" "$work/log"; }; then
            return
        fi
        printf 'Publish %s: unexpected outcome (exit %s; mutations: %s)\n' "$1" "$outcome" "$(paste -sd, mutations)" >&2
        cat "$work/log" >&2
        exit 1
    }
    assert_published_pair() {
        jq -e '.draft == false' remote/release.json >/dev/null
        (cd remote && shasum -a 256 -c SHA256SUMS.txt >/dev/null)
    }

    seed_release absent
    publish_case moved-create 'does not match the verified commit' ''
    publish_case missing 'Could not resolve the remote release tag' ''
    publish_case moved-during-peel 'does not match the verified commit' ''
    publish_case lookup-error '-' ''
    publish_case malformed-list 'invalid paginated response' ''
    all_writes=$(printf 'create\nupload %s\nupload SHA256SUMS.txt\npublish' "$dmg")
    publish_case annotated '' "$all_writes"
    assert_published_pair
    seed_release absent
    publish_case lightweight '' "$all_writes"
    assert_published_pair
    seed_release absent
    publish_case stale-list '' "$all_writes"
    assert_published_pair
    for invalid in create-empty create-no-id create-other-tag create-published create-foreign; do
        seed_release absent
        publish_case "$invalid" 'Invalid draft creation response' 'create'
        jq -e '.draft' remote/release.json >/dev/null
    done

    for race in moved-during-publish concurrent-publish; do
        seed_release owned
        cp "dist/$dmg" dist/SHA256SUMS.txt remote/
        publish_case "$race" 'Review the published release' 'publish'
        assert_published_pair
    done

    for existing_version in v1.10.0 v1.2.2; do
        seed_release owned
        cp "dist/$dmg" dist/SHA256SUMS.txt remote/
        jq -n --arg tag "$existing_version" \
            '{id:43, tag_name:$tag, draft:false, prerelease:false}' > remote/latest
        if [[ "$existing_version" == v1.10.0 ]]; then
            publish_case latest-lookup-error 'fixture: final release list lookup failed' ''
            jq -e '.draft' remote/release.json >/dev/null
            jq -e --arg tag "$existing_version" '.tag_name == $tag' remote/latest >/dev/null
        fi
        publish_case "latest-$existing_version" '' 'publish'
        assert_published_pair
        expected_latest=$TAG_NAME
        [[ "$existing_version" != v1.10.0 ]] || expected_latest=$existing_version
        if [[ $(jq -r .tag_name remote/latest) != "$expected_latest" ]]; then
            printf 'Publish with latest %s: expected latest %s, got %s.\n' \
                "$existing_version" "$expected_latest" "$(jq -r .tag_name remote/latest)" >&2
            exit 1
        fi
    done

    seed_release published
    publish_case moved-existing 'does not match the verified commit' ''
    printf 'different rebuild\n' > "dist/$dmg"
    (cd dist && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    publish_case failed-reupload '' ''
    assert_published_pair
    jq -e '.body == "Published notes must not change"' remote/release.json >/dev/null
    publish_case published-rerun '' ''
    publish_case starter-published 'asset has no verified digest' ''
    if grep -Fq 'manual recovery' "$work/log"; then exit 1; fi
    assert_published_pair
    rm remote/SHA256SUMS.txt
    publish_case published-incomplete 'has no matching checksum' ''
    [[ ! -e remote/SHA256SUMS.txt ]] || exit 1
    printf '%s  %s\n' "$original_digest" "$dmg" > remote/SHA256SUMS.txt
    cp "remote/$dmg" "dist/$dmg"
    cp remote/SHA256SUMS.txt dist/
    printf 'wrong checksums\n' > remote/SHA256SUMS.txt
    publish_case published-corrupt 'has no matching checksum' ''

    for kind in foreign foreign-author old-target; do
        seed_release "$kind"
        publish_case "$kind" 'Refusing to modify an unrelated draft' ''
    done
    seed_release foreign
    cp "dist/$dmg" remote/
    publish_case starter-foreign 'Refusing to modify an unrelated draft' ''
    if grep -Fq 'manual recovery' "$work/log"; then exit 1; fi
    cmp -s "dist/$dmg" "remote/$dmg"
    seed_release owned
    publish_case duplicate 'multiple releases match the tag' ''
    publish_case changed-owner 'is no longer our draft' ''
    publish_case moved-after-upload 'does not match the verified commit' "upload $dmg"
    jq -e '.draft' remote/release.json >/dev/null
    publish_case starter 'asset has no verified digest' ''
    grep -Fq "Incomplete upload (starter) for $dmg in workflow-owned draft $TAG_NAME (release ID 42)" "$work/log"
    grep -Fq 'docs/DEVELOPMENT.md' "$work/log"
    grep -Fq 'manual recovery' "$work/log"
    cmp -s owned.json remote/release.json
    cmp -s "dist/$dmg" "remote/$dmg"
    publish_case missing-digest 'asset has no verified digest' ''
    if grep -Fq 'manual recovery' "$work/log"; then exit 1; fi
    publish_case starter-changed-owner 'is no longer our draft' ''
    if grep -Fq 'manual recovery' "$work/log"; then exit 1; fi
    rm -f remote/assets-read
    publish_case starter-moved-tag 'does not match the verified commit' ''
    if grep -Fq 'manual recovery' "$work/log"; then exit 1; fi
    touch remote/extra
    publish_case extra-asset 'has unexpected assets' ''
    rm remote/extra
    printf 'different rebuild\n' > "dist/$dmg"
    (cd dist && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    publish_case draft-retry '' $'upload SHA256SUMS.txt\npublish'
    assert_published_pair
    [[ $(shasum -a 256 "remote/$dmg" | cut -d ' ' -f 1) == "$original_digest" ]] || exit 1

    seed_release owned
    printf 'incomplete checksum bytes\n' > remote/SHA256SUMS.txt
    printf 'synthetic release image\n' > "remote/$dmg"
    publish_case starter-checksum 'asset has no verified digest' ''
    grep -Fq "Incomplete upload (starter) for SHA256SUMS.txt in workflow-owned draft $TAG_NAME (release ID 42)" "$work/log"
    cmp -s owned.json remote/release.json
    [[ $(<remote/SHA256SUMS.txt) == 'incomplete checksum bytes' ]]
    # Model the remote asset list after a maintainer removes only the starter.
    mv remote/SHA256SUMS.txt "$work/recovered-checksum"
    publish_case after-manual-recovery '' $'upload SHA256SUMS.txt\npublish'
    assert_published_pair
    [[ $(shasum -a 256 "remote/$dmg" | cut -d ' ' -f 1) == "$original_digest" ]] || exit 1

    seed_release owned
    publish_case draft-retry-empty '' "$(printf 'rebind\nupload %s\nupload SHA256SUMS.txt\npublish' "$dmg")"
    assert_published_pair
    cmp -s "remote/$dmg" "dist/$dmg"
    jq -e '.body | endswith("\n\nFixture notes")' remote/release.json >/dev/null
    seed_release owned
    printf '%s  %s\n' "$original_digest" "$dmg" > remote/SHA256SUMS.txt
    publish_case draft-missing-original 'original DMG for draft' ''
    rm remote/SHA256SUMS.txt
    printf 'synthetic release image\n' > "dist/$dmg"
    (cd dist && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    publish_case fail-checksum-upload 'fixture: checksum upload failed' "$(printf 'upload %s\nupload SHA256SUMS.txt' "$dmg")"
    jq -e '.draft' remote/release.json >/dev/null
    publish_case still-draft '-' $'upload SHA256SUMS.txt\npublish'
    jq -e '.draft' remote/release.json >/dev/null
    publish_case draft-retry-complete '' 'publish'
    assert_published_pair

    failed=0
    seed_release published
    jq '.prerelease = true' remote/release.json > prerelease.json
    mv prerelease.json remote/release.json
    (publish_case published-prerelease 'is a prerelease' '') || failed=1
    jq -e '.draft == false and .prerelease == true' remote/release.json >/dev/null
    assert_published_pair

    seed_release absent
    jq '.draft = false' owned.json > remote/release.json
    cp "dist/$dmg" dist/SHA256SUMS.txt remote/
    printf 'image built after the tag moved\n' > "dist/$dmg"
    (cd dist && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    publish_case published-marked-rebuild '' ''
    (EXPECTED_SHA="$MOVED_SHA" publish_case published-recorded-sha 'Published release' '') || failed=1
    assert_published_pair

    # A valid checksum does not make an empty local image publishable.
    cp "dist/$dmg" original.dmg
    : > "dist/$dmg"
    (cd dist && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    seed_release absent
    : > mutations
    outcome=0
    /bin/bash -eo pipefail verify.sh > "$work/log" 2>&1 || outcome=$?
    if [[ "$outcome" == 0 ]] || ! grep -Fq 'DMG is empty' "$work/log"; then
        printf 'Verify empty local image: expected rejection (exit %s).\n' "$outcome" >&2
        cat "$work/log" >&2
        failed=1
    fi
    outcome=0
    CASE=empty-local /bin/bash -eo pipefail publish.sh > "$work/log" 2>&1 || outcome=$?
    if [[ "$outcome" == 0 || -s mutations ]] || ! grep -Fq 'DMG is empty' "$work/log"; then
        printf 'Publish empty local image: expected rejection without writes (exit %s; mutations: %s).\n' \
            "$outcome" "$(paste -sd, mutations)" >&2
        cat "$work/log" >&2
        failed=1
    fi
    mv original.dmg "dist/$dmg"
    (cd dist && shasum -a 256 "$dmg" > SHA256SUMS.txt)

    seed_release published
    # The release has matching checksums, even for the empty image.
    : > "remote/$dmg"
    (cd remote && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    assert_published_pair
    (publish_case published-empty 'Remote DMG size is invalid' '') || failed=1
    empty_digest=$(shasum -a 256 "remote/$dmg" | cut -d ' ' -f 1)
    jq --arg empty "$empty_digest" --arg original "$original_digest" \
        '.body |= sub($original; $empty)' owned.json > remote/release.json
    (publish_case draft-empty 'Remote DMG size is invalid' '') || failed=1
    jq '.draft = false | .body = "Published notes must not change"' owned.json > remote/release.json
    printf 'x' > "remote/$dmg"
    (cd remote && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    publish_case published-one-byte '' ''
    printf 'Published image control: nonempty image with matching checksum accepted without mutation.\n'
    limit=$((50 * 1024 * 1024))
    for size in "$limit" "$((limit + 1))"; do
        dd if=/dev/null of="remote/$dmg" bs=1 seek="$size" 2>/dev/null
        (cd remote && shasum -a 256 "$dmg" > SHA256SUMS.txt)
        expected=''
        [[ "$size" == "$limit" ]] || expected='50 MiB limit'
        (publish_case "published-size-$size" "$expected" '') || failed=1
    done
    [[ "$failed" == 0 ]] || exit 1
    printf 'Release tag publication: 53 cases passed.\n'
)

if [[ -n $selected_command ]]; then
    schedule_launch_cases
    echo "Unknown fixture case: $selected_command $selected_scenario" >&2
    exit 2
fi

mkfifo "$tmp/completed"
exec 9<>"$tmp/completed"
trap cleanup_fixture_workers EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
set -m
schedule_fixture other scanner 'Static scanner' test_static_scanner
schedule_fixture distribution dmg 'DMG publication and release artifact' test_dmg_and_guide
schedule_fixture distribution dmg 'DMG slice versions' test_slice_versions
schedule_fixture other cli 'CLI diagnostics' /bin/bash "$ROOT/Tests/test-cli-diagnostics.sh"
schedule_fixture install bundle 'Build lifecycle' /bin/bash "$ROOT/test-lifecycle-build.sh"
schedule_fixture other version 'Version bump cleanup' test_version_bump_cleanup
schedule_fixture other version 'Version bump editor races' test_version_bump_races
schedule_fixture other version 'Version bump rollback and signals' test_version_bump_rollback
schedule_fixture distribution version 'Tag verification' test_tag_verification
schedule_fixture distribution sign 'Signing setup race' /bin/bash "$ROOT/Tests/test-signing-setup-race.sh"
schedule_fixture distribution sign 'Signing verification' test_signing_verification
schedule_fixture install launch 'Competing launch writers' test_competing_launch_writers
if selected install launch; then schedule_launch_cases; fi
if [[ -n $selected_units ]]; then
    schedule_fixture other updater 'Updater bundle version' /bin/bash "$ROOT/Tests/Fixtures/test-updater-bundle-version.sh"
    schedule_fixture distribution voiceover 'VoiceOver focus' /bin/bash "$ROOT/Tests/test-voiceover-focus.sh"
fi
while (( fixture_count > 0 )); do wait_fixture; done
if (( fixture_status == 0 )) || [[ -n $selected_units ]]; then
    schedule_fixture distribution publish 'Release publication' test_release_publication
    if (( fixture_count > 0 )); then wait_fixture; fi
fi

if [[ -n $results ]]; then
    # Worker markers are timestamped at completion, not when a slot is reaped.
    # Measure the span across the whole unit without starting a timer process per case.
    python3 - "$tmp/timing" "$results" "${units[@]}" <<'PY'
from pathlib import Path
import sys

timing, results = map(Path, sys.argv[1:3])
for unit in sys.argv[3:]:
    markers = timing / unit
    if (markers / "failed").exists():
        continue
    end = max(path.stat().st_mtime_ns for path in markers.glob("*.end"))
    elapsed_ms = (end - (markers / "start").stat().st_mtime_ns) // 1_000_000
    if elapsed_ms < 0:
        sys.exit(f"Clock moved backward during lifecycle unit {unit}")
    (results / f"{unit}.ms").write_text(f"{elapsed_ms}\n", encoding="ascii")
PY
fi
exit "$fixture_status"
