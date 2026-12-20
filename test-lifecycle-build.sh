#!/bin/bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -P -- "${script_path%/*}/"
ROOT=$PWD
sandbox=$(mktemp -d)
sandbox=$(cd "$sandbox" && pwd -P)
trap '/bin/rm -rf "$sandbox"' EXIT
export sandbox HOME="$sandbox/home" PATH="$sandbox/bin:/usr/bin:/bin" SIGN_IDENTITY=-
unset CDPATH
cd "$sandbox"
mkdir -p bin home first second caller search
source_with_newline="$sandbox/source with space"$'\n'
for source in "$sandbox/source-a" "$sandbox/source-b" "$source_with_newline"; do
    mkdir -p "$source/Sources/DoorayBoardCore"
    cp "$ROOT/build.sh" "$source/"
    cp "$ROOT/Sources/DoorayBoardCore/DomainModels.swift" "$source/Sources/DoorayBoardCore/"
done

cat > bin/swift <<'STUB'
#!/bin/bash
set -eu
[[ $1 == build && $2 == --package-path && $3 == "$sandbox/"* && -d $3/Sources ]]
if [[ ${!#} == --show-bin-path ]]; then
    printf '%s\n' "${fixture_release:-$sandbox/$writer}"
fi
STUB
cat > bin/codesign <<'STUB'
#!/bin/bash
set -eu
app=${!#}
[[ $app == "$sandbox/"* && -f $app/Contents/MacOS/DoorayBoard ]]
if [[ $1 == --verify && $app != */.dooray-board-install.*/DoorayBoard.app ]]; then
    case $scenario:$writer in
        verification:*) exit 1 ;;
        race:first|mixed-writers:first|lost-ownership:first)
            # Stop just after the first publication; signal only this fixture shell.
            printf 'swapped\n' >&7
            read -r -t 10 action <&8
            [[ $action == interrupt ]]
            [[ $PPID == "${FIXTURE_TARGET_PID:-}" ]] || exit 90
            /bin/kill -TERM "$PPID"
            ;;
    esac
elif [[ $1 == --verify && $scenario:$writer == race:second ]]; then
    printf 'staged\n' >&6
fi
STUB
cat > bin/rm <<'STUB'
#!/bin/bash
set -eu
[[ $# == 2 && $1 == -rf ]]
case $2 in
    "$sandbox/"*/.dooray-board-install.*)
        if [[ $scenario == cleanup && -d $2/Previous.app ]]; then
            touch "$sandbox/cleanup-attempted"
            exit 73
        fi
        ;;
    "$sandbox/"*/DoorayBoard.app) ;;
    *) exit 90 ;;
esac
exec /bin/rm "$@"
STUB
chmod +x bin/*
for writer in first second; do printf '%s\n' "$writer" > "$writer/DoorayBoard"; done

fail() {
    printf 'Build lifecycle: %s\n' "$1" >&2
    exit 1
}

prepare_previous() {
    export APP_PARENT="$sandbox/$1"
    app="$APP_PARENT/DoorayBoard.app"
    binary="$app/Contents/MacOS/DoorayBoard"
    mkdir -p "${binary%/*}"
    printf 'previous\n' > "$binary"
    /usr/bin/plutil -create xml1 "$app/Contents/Info.plist"
    /usr/bin/plutil -insert CFBundleIdentifier -string io.github.ddangjin.dooray-board "$app/Contents/Info.plist"
}

cases=(verification cleanup race mixed-writers lost-ownership absolute cdpath newline source-and-release-newline)
failed=0
passed=0
for case_name in "${cases[@]}"; do
    if [[ $# != 0 && $case_name != "$1" ]]; then continue; fi
    if (
        export scenario=$case_name writer=second
        status=0
        case $case_name in
            verification)
                prepare_previous "$case_name"
                /bin/bash source-a/build.sh > build.log 2>&1 || status=$?
                [[ $status == 1 && $(<"$binary") == previous ]] || fail 'failed verification did not restore the previous app'
                ;;
            cleanup)
                prepare_previous "$case_name"
                ( /bin/bash source-a/build.sh && touch "$sandbox/restarted" ) > build.log 2>&1 || status=$?
                [[ -f cleanup-attempted && $(<"$binary") == second ]] || fail 'fixture did not reach post-install backup cleanup'
                [[ $status == 0 && -f restarted ]] || fail "post-commit cleanup blocked restart (exit $status)"
                grep -Fq 'Warning:' build.log || fail 'a retained backup was not reported'
                backups=("$APP_PARENT"/.dooray-board-install.*/Previous.app)
                [[ ${#backups[@]} == 1 && $(<"${backups[0]}/Contents/MacOS/DoorayBoard") == previous ]] ||
                    fail 'a failed cleanup did not leave the previous app at the reported path'
                ;;
            race)
                prepare_previous "$case_name"
                ln -s "$APP_PARENT" "$sandbox/race-alias"
                mkfifo first-ready first-release second-ready second-result || fail 'cannot create race pipes'
                exec 7<>first-ready 8<>first-release 6<>second-ready 5<>second-result
                writer=first /bin/bash -c 'export FIXTURE_TARGET_PID=$$; exec /bin/bash source-a/build.sh' > first.log 2>&1 &
                first=$!
                if ! read -r -t 5 ready <&7 || [[ $ready != swapped || $(<"$binary") != first ]]; then
                    printf 'interrupt\n' >&8
                    wait "$first" || true
                    fail 'fixture did not pause the first published app'
                fi
                (
                    APP_PARENT="$sandbox/race-alias" /bin/bash source-b/build.sh > second.log 2>&1 || status=$?
                    printf '%s\n' "$status" >&5
                ) &
                second=$!
                staged=
                read -r -t 5 staged <&6 || true
                second_status=
                read -r -t 1 second_status <&5 || true
                during=$(<"$binary")
                printf 'interrupt\n' >&8
                wait "$first" || status=$?
                wait "$second"
                if [[ -z $second_status ]]; then read -r -t 1 second_status <&5; fi
                if [[ $staged != staged || $during != first || $status != 143 || $second_status != 0 || $(<"$binary") != second ]]; then
                    printf 'Build race: staged=%s during=%s installed=%s first exit=%s second exit=%s\n' \
                        "$staged" "$during" "$(<"$binary")" "$status" "$second_status" >&2
                    exit 1
                fi
                ;;
            mixed-writers|lost-ownership)
                prepare_previous "$case_name"
                if [[ $case_name == mixed-writers ]]; then
                    /usr/bin/xcrun swiftc -warnings-as-errors -swift-version 6 -o "$sandbox/updater" \
                        "$ROOT/Sources/DoorayBoardAdapters/UpdateBundleSwap.swift" "$ROOT/Tests/Fixtures/UpdateBundleSwapFixture.swift" || exit 1
                fi
                mkfifo "$case_name-ready" "$case_name-release" "$case_name-result" || fail 'cannot create update pipes'
                exec 7<>"$case_name-ready" 8<>"$case_name-release" 5<>"$case_name-result"
                writer=first /bin/bash -c 'export FIXTURE_TARGET_PID=$$; exec /bin/bash source-a/build.sh' > first.log 2>&1 &
                first=$!
                if ! read -r -t 5 ready <&7 || [[ $ready != swapped || $(<"$binary") != first ]]; then
                    printf 'interrupt\n' >&8
                    wait "$first" || true
                    fail 'fixture did not pause the published build before verification'
                fi
                mkdir -p "$APP_PARENT/staged.app/Contents/MacOS"
                printf 'update\n' > "$APP_PARENT/staged.app/Contents/MacOS/DoorayBoard"
                if [[ $case_name == mixed-writers ]]; then
                    (
                        swap_status=0
                        "$sandbox/updater" "$APP_PARENT" publish || swap_status=$?
                        printf '%s\n' "$swap_status" >&5
                    ) &
                    updater=$!
                    completed_while_locked=false
                    if read -r -t 1 swap_status <&5; then completed_while_locked=true; fi
                    during=$(<"$binary")
                else
                    # A writer outside the locking protocol put a different bundle in place.
                    mv -h "$app" "$APP_PARENT/displaced.app"
                    mv -h "$APP_PARENT/staged.app" "$app"
                fi
                printf 'interrupt\n' >&8
                wait "$first" || status=$?
                if [[ $case_name == mixed-writers ]]; then
                    wait "$updater"
                    if ! $completed_while_locked; then read -r -t 1 swap_status <&5; fi
                    if $completed_while_locked || [[ $during != first || $status != 143 || $swap_status != 0 || $(<"$binary") != update ]]; then
                        fail "build lock: updater completed early=$completed_while_locked, app during=$during, exit=$status/$swap_status, final=$(<"$binary")"
                    fi
                else
                    [[ $status != 0 && $(<"$binary") == update ]] || fail "rollback clobbered a different bundle (exit $status)"
                    backups=("$APP_PARENT"/.dooray-board-install.*/Previous.app)
                    [[ ${#backups[@]} == 1 && $(<"${backups[0]}/Contents/MacOS/DoorayBoard") == previous ]] ||
                        fail 'rollback did not preserve the original bundle for recovery'
                fi
                ;;
            *)
                name='build output'
                mkdir -p "caller/$name" "search/$name" 'caller/newline output'
                cd caller
                source_script="$sandbox/source-a/build.sh"
                export CDPATH="$sandbox/search"
                case $case_name in
                    absolute) input="$PWD/absolute $name"; expected=$input; wrong="$sandbox/search/$name" ;;
                    cdpath) input=$name; expected="$PWD/$name"; wrong="$sandbox/search/$name" ;;
                    newline) wrong="$PWD/newline output"; expected="$wrong"$'\n'; input=$expected ;;
                    source-and-release-newline)
                        source_script="$source_with_newline/build.sh"
                        export fixture_release="$sandbox/release with space"$'\n'
                        mkdir "$fixture_release"
                        cp ../second/DoorayBoard "$fixture_release/"
                        input="$PWD/source and release"; expected=$input; wrong="$sandbox/search/$name"
                        ;;
                esac
                APP_PARENT="$input" /bin/bash "$source_script" > ../build.log 2>&1 || status=$?
                if [[ $status != 0 || -e $wrong/DoorayBoard.app ]] ||
                    ! cmp -s "$expected/DoorayBoard.app/Contents/MacOS/DoorayBoard" ../second/DoorayBoard; then
                    printf 'Build %s: exit=%s; expected app under %q, not %q.\n' "$case_name" "$status" "$expected" "$wrong" >&2
                    cat ../build.log >&2
                    exit 1
                fi
                ;;
        esac
    ); then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
    fi
done
printf 'Build lifecycle: %d passed, %d failed.\n' "$passed" "$failed"
[[ $failed == 0 && $passed != 0 ]]
