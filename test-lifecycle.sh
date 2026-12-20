#!/bin/bash
set -euo pipefail
ROOT=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for name in $(git rev-parse --local-env-vars); do unset "$name"; done
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TEMPLATE_DIR=
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.com
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
"$ROOT/test-lifecycle-build.sh"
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
        [[ $SCENARIO == stuck || $SCENARIO == relative || $SCENARIO == unrelated ]] || exit 1
        echo 99999999 ;;
    lsof) [[ $SCENARIO != unrelated ]] || { echo n/other/DoorayBoard; exit; }
        echo "n$sandbox/DoorayBoard.app/Contents/MacOS/DoorayBoard" ;;
    ps) [[ $SCENARIO != unrelated ]] || { echo /other/DoorayBoard; exit; }
        [[ $SCENARIO != relative ]] || { echo ./DoorayBoard; exit; }
        echo "$sandbox/DoorayBoard.app/Contents/MacOS/DoorayBoard --display Demo" ;;
    rm) for arg do case $arg in -*|"$sandbox"/*|"$HOME"/*) ;; *) exit 90 ;; esac; done
        exec /bin/rm "$@" ;;
    pkill|kill|sleep) exit 0 ;;
esac
STUB
chmod +x bin/stub
for name in launchctl pgrep pkill ps lsof kill sleep rm; do ln -s stub "bin/$name"; done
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
    for scenario in bootout domain stuck relative query foreign link; do run_case "$command" "$scenario" 1; done
    for scenario in absent raced unrelated normal; do run_case "$command" "$scenario" 0; done
done
run_case uninstall missing 0
run_case install-launchagent bootstrap 1
)

# DMG publication tests (synthetic slices, no signing or image creation on the host).
(
    set -euo pipefail
    work="$tmp/dmg publication"
    export TMPDIR="$work/stage"
    mkdir -p "$work"/{bin,checkout/Sources/DoorayBoardCore,slices,stage}
    cp "$ROOT/package-dmg.sh" "$work/checkout/"
    cp "$ROOT/Sources/DoorayBoardCore/DomainModels.swift" "$work/checkout/Sources/DoorayBoardCore/"
    version=$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$work/checkout/Sources/DoorayBoardCore/DomainModels.swift")
    dmg="DoorayBoard-$version-universal.dmg"
    for file in AppIcon.icns DoorayBoard.arm64 DoorayBoard.x86_64; do
        printf 'synthetic slice\n' > "$work/slices/$file"
    done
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
[[ -d "${!#}" ]]
SH
    cat > "$work/bin/hdiutil" <<'SH'
#!/bin/bash
set -eu
case "$1" in
    create)
        printf '%s synthetic image\n' "$PACKAGE_WRITER" > "${!#}"
        [[ "$FAIL_PHASE" != create ]]
        ;;
    verify)
        [[ $(<"$2") == "$PACKAGE_WRITER synthetic image" && "$FAIL_PHASE" != verify ]] || exit 1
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
destination=${!#}
source=${@:(($# - 1)):1}
if [[ "$destination" == "$OUTPUT_DIR/SHA256SUMS.txt" && "$source" != */backup/* ]]; then
    case "$FAIL_PHASE" in
        replace) exit 1 ;;
        signal) /bin/kill -TERM "$PPID"; exit 1 ;;
        concurrent)
            if [[ "$PACKAGE_WRITER" == first ]]; then
                printf 'publishing\n' > "$DMG_FIXTURE/first-ready"
                read -r -t 10 release < "$DMG_FIXTURE/first-release"
                [[ "$release" == continue ]]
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
exec /bin/mv "$@"
SH
    chmod +x "$work/bin/"*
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
    package() {
        local status=0 writer="${3:-new}" log="$work/log${3:+-$3}"
        PATH="$work/bin:$PATH" OUTPUT_DIR="$output" DMG_NAME="$dmg" FAIL_PHASE="$1" SIGN_IDENTITY=- NOTARY_PROFILE='' \
            DMG_FIXTURE="$work" PACKAGE_WRITER="$writer" \
            "$work/checkout/package-dmg.sh" --from-slices "$work/slices" > "$log" 2>&1 || status=$?
        [[ "$status" == "$2" ]] || fail "expected exit $2, got $status ($writer)"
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
    printf 'DMG publication: 13 cases passed.\n'
)

# Tag verification tests (run the workflow's actual verification shell block).
(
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
    cp "$ROOT/"{bump-version.sh,README.md,AGENTS.md,build.sh} .
    cp "$ROOT/docs/"{PARITY_MATRIX.md,USAGE.md} docs/
    cp "$ROOT/Sources/DoorayBoardCore/DomainModels.swift" Sources/DoorayBoardCore/
    version=$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' Sources/DoorayBoardCore/DomainModels.swift)
    export TAG_NAME="v$version" GITHUB_OUTPUT="$work/workflow-output"
    git init -q
    original=$(echo original | git commit-tree "$(git write-tree)")
    git tag "$TAG_NAME" "$original"
    printf 'same version, different commit\n' > marker
    git update-index --add --cacheinfo 100644,"$(git hash-object -w marker)",marker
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
    printf 'Release tag verification: 5 cases passed.\n'
)

# Publication tests run the workflow shell; no GitHub account or network is used.
(
    set -euo pipefail
    work="$tmp/release-publication"
    mkdir -p "$work"/{bin,dist}
    extract_step() {
        awk -v step_name="      - name: $1" '
            $0 == step_name { step=1; next }
            step && /^        run: \|$/ { body=1; next }
            body && /^          / { print substr($0, 11); next }
            body && /^$/ { print; next }
            body { exit }
        ' "$ROOT/.github/workflows/release.yml"
    }
    extract_step 'Verify tag and downloaded package' > "$work/verify.sh"
    extract_step 'Upload GitHub Release assets' > "$work/publish.sh"
    [[ -s "$work/verify.sh" && -s "$work/publish.sh" ]] || { echo 'Release publication shell steps missing' >&2; exit 1; }

    cd "$work"
    export TAG_NAME=v1.2.3 EXPECTED_SHA=1111111111111111111111111111111111111111
    export MOVED_SHA=2222222222222222222222222222222222222222
    export ANNOTATED_SHA=3333333333333333333333333333333333333333
    export GH_TOKEN=fixture-token GH_REPO=fixture/release TMPDIR="$work"
    dmg="DoorayBoard-${TAG_NAME#v}-universal.dmg"
    printf 'synthetic release image\n' > "dist/$dmg"
    (cd dist && shasum -a 256 "$dmg" > SHA256SUMS.txt)
    cat > bin/sha256sum <<'SH'
#!/bin/bash
exec shasum -a 256 "$@"
SH
    cat > bin/git <<'SH'
#!/bin/bash
set -eu
[[ $# == 2 && $1 == rev-parse && $2 == HEAD ]]
echo "$EXPECTED_SHA"
SH
    cat > bin/gh <<'SH'
#!/bin/bash
set -eu
[[ $GH_TOKEN == fixture-token && $GH_REPO == fixture/release ]]
case "$1" in
    api)
        [[ $# == 6 && $3 == --method && $4 == GET && $5 == --jq ]]
        case "$2" in
            "repos/{owner}/{repo}/git/ref/tags/$TAG_NAME")
                echo ref >> events
                if [[ $CASE == missing ]]; then exit 1; fi
                if [[ $CASE == annotated || $CASE == moved-during-peel ]]; then
                    if [[ $CASE == moved-during-peel ]] && grep -qx peel events; then
                        echo "commit $MOVED_SHA"
                    else
                        echo "tag $ANNOTATED_SHA"
                    fi
                elif { [[ $CASE == moved-create || $CASE == moved-existing ]] && grep -qx view events; } ||
                     { [[ $CASE == moved-after-upload ]] && grep -qx upload events; }; then
                    echo "commit $MOVED_SHA"
                else
                    echo "commit $EXPECTED_SHA"
                fi
                ;;
            "repos/{owner}/{repo}/git/tags/$ANNOTATED_SHA")
                echo peel >> events
                echo "commit $EXPECTED_SHA"
                ;;
            *) exit 99 ;;
        esac
        ;;
    release)
        [[ $3 == "$TAG_NAME" ]]
        case "$2" in
            view)
                echo view >> events
                [[ $CASE == existing || $CASE == moved-existing || $CASE == moved-after-upload ]]
                ;;
            create|upload|edit) echo "$2" >> events ;;
            *) exit 99 ;;
        esac
        ;;
    *) exit 99 ;;
esac
SH
    # The Ubuntu runner calls GNU sed; adapt its in-place flag for macOS fixtures.
    if [[ $(uname -s) == Darwin ]]; then
        cat > bin/sed <<'SH'
#!/bin/bash
set -eu
[[ $1 == -i ]]
shift
exec /usr/bin/sed -i '' "$@"
SH
    fi
    chmod +x bin/*
    export PATH="$work/bin:$PATH"

    publish_case() {
        local outcome=0
        : > events
        bash -eo pipefail verify.sh > "$work/log" 2>&1
        CASE="$1" bash -eo pipefail publish.sh >> "$work/log" 2>&1 || outcome=$?
        if [[ -z "$2" ]]; then
            if [[ "$outcome" == 0 && $(<events) == "$3" ]]; then return; fi
        elif [[ "$outcome" != 0 && $(<events) == "$3" ]] && grep -Fq "$2" "$work/log"; then
            return
        fi
        printf 'Publish %s: unexpected outcome (exit %s; events: %s)\n' "$1" "$outcome" "$(paste -sd, events)" >&2
        cat "$work/log" >&2
        exit 1
    }
    publish_case moved-create 'does not match the verified commit' $'view\nref'
    publish_case moved-existing 'does not match the verified commit' $'view\nref'
    publish_case moved-after-upload 'does not match the verified commit' $'view\nref\nupload\nref'
    publish_case missing 'Could not resolve the remote release tag' $'view\nref'
    publish_case moved-during-peel 'does not match the verified commit' $'view\nref\npeel\nref'
    publish_case annotated '' $'view\nref\npeel\nref\ncreate'
    publish_case lightweight '' $'view\nref\ncreate'
    publish_case existing '' $'view\nref\nupload\nref\nedit'
    printf 'Release tag publication: 8 cases passed.\n'
)
