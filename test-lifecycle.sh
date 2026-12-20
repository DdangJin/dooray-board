#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for name in $(git rev-parse --local-env-vars); do unset "$name"; done
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TEMPLATE_DIR=
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.com
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
(
export sandbox="$tmp/launch" HOME="$tmp/home"
export PATH="$sandbox/bin:$PATH"
mkdir -p "$sandbox/bin" "$HOME/Library/LaunchAgents"
cd "$sandbox"
for script in install-launchagent.sh uninstall.sh launchagent-common.sh; do
    [[ -f $ROOT/$script ]] || continue
    sed -e 's|/Applications/|$sandbox/|g' -e 's|/tmp/dooray-board|$sandbox/dooray-board|g' "$ROOT/$script" > "$script"
done
cat > bin/stub <<'STUB'
#!/bin/bash
echo "${0##*/} $*" >> "$sandbox/events"
case ${0##*/} in
    launchctl)
        case $1 in
            print) [[ $SCENARIO != domain ]] || exit 1
                [[ $2 == */*/* && ! -e registered ]] && exit 113
                exit 0 ;;
            bootout) [[ $SCENARIO != bootout ]] || exit 5
                rm -f "$sandbox/registered"
                [[ $SCENARIO != raced ]] ;;
            bootstrap) [[ $SCENARIO != bootstrap ]] ;;
            *) exit 0 ;;
        esac ;;
    pgrep) [[ $SCENARIO != query ]] || exit 2
        [[ $SCENARIO == stuck || $SCENARIO == unrelated ]] || exit 1
        echo 99999999 ;;
    ps) [[ $SCENARIO != unrelated ]] || { echo /other/DoorayBoard; exit; }
        echo "$sandbox/DoorayBoard.app/Contents/MacOS/DoorayBoard --display Demo" ;;
    rm) for arg do case $arg in -*|"$sandbox"/*|"$HOME"/*) ;; *) exit 90 ;; esac; done
        exec /bin/rm "$@" ;;
    pkill|kill|sleep) exit 0 ;;
esac
STUB
chmod +x bin/stub
for name in launchctl pgrep pkill ps kill sleep rm; do ln -s stub "bin/$name"; done
kill() { "$sandbox/bin/kill" "$@"; }
export -f kill
label=io.github.ddangjin.dooray-board
plist="$HOME/Library/LaunchAgents/$label.plist"
app="$sandbox/DoorayBoard.app"
lock="$sandbox/dooray-board-$(id -u).lock"
touch "$lock" "$sandbox/.DoorayBoard.app.old.other"
run_case() {
    local command=$1 expected=$3 result=0
    export SCENARIO=$2
    /bin/rm -rf "$app"
    mkdir -p "$app/Contents/MacOS"
    touch "$app/Contents/MacOS/DoorayBoard"
    chmod +x "$app/Contents/MacOS/DoorayBoard"
    plutil -create xml1 "$app/Contents/Info.plist"
    plutil -insert CFBundleIdentifier -string "$label" "$app/Contents/Info.plist"
    echo original > "$plist"
    touch registered
    case $SCENARIO in
        absent) /bin/rm -f registered ;;
        missing) /bin/rm -rf "$app" ;;
        foreign) plutil -replace CFBundleIdentifier -string other "$app/Contents/Info.plist" ;;
        link) mv "$app" "$sandbox/target-$command"; ln -s "$sandbox/target-$command" "$app" ;;
    esac
    : > events
    bash "$command.sh" > output 2>&1 || result=$?
    if [[ $result != "$expected" ]]; then echo "$command $2: expected $expected, got $result"; cat output events; exit 1; fi
    [[ -f $lock && -f $sandbox/.DoorayBoard.app.old.other ]]
    if [[ $result != 0 ]]; then
        ! grep -Eq 'Installed and started|Removed LaunchAgent' output || exit 1
        if [[ $SCENARIO != bootstrap ]]; then
            [[ $(cat "$plist") == original && -d $app ]]
            ! grep -q 'launchctl bootstrap' events || exit 1
        fi
    elif [[ $command == uninstall ]]; then
        [[ ! -e $app && ! -e $plist ]]
    else
        plutil -lint "$plist" >/dev/null
        grep -q 'launchctl bootstrap' events
    fi
    if [[ $SCENARIO == unrelated ]]; then ! grep -Eq '^(p?kill) ' events || exit 1; fi
    if [[ $SCENARIO == stuck ]]; then grep -q 'kill -KILL 99999999' events; fi
    echo "PASS $command $2"
}
for command in install-launchagent uninstall; do
    for scenario in bootout domain stuck query foreign link; do run_case "$command" "$scenario" 1; done
    for scenario in absent raced unrelated normal; do run_case "$command" "$scenario" 0; done
done
run_case uninstall missing 0
run_case install-launchagent bootstrap 1
)
