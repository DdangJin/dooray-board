#!/bin/bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"

# Only the CI matrix pairs suites. Each child owns its own traps and workspace.
if [[ $# == 3 && $2 == --with-lifecycle ]]; then
    case "$1:$3" in
        DoorayBoardCoreTests:install|DoorayBoardAdaptersTests:other|DoorayBoardUITests:distribution) ;;
        *) echo "Invalid test and lifecycle pairing" >&2; exit 2 ;;
    esac
    # Keep lifecycle output from splitting Swift test result lines in the CI log.
    lifecycle_log=$(mktemp)
    trap 'rm -f "$lifecycle_log"' EXIT
    /bin/bash ./test-lifecycle.sh --group "$3" > "$lifecycle_log" 2>&1 &
    lifecycle=$!
    trap 'kill -TERM "$lifecycle" 2>/dev/null || :; wait "$lifecycle" || :; exit 1' HUP INT TERM
    swift_status=0 lifecycle_status=0
    /bin/bash ./test.sh "$1" || swift_status=$?
    wait "$lifecycle" || lifecycle_status=$?
    trap - HUP INT TERM
    cat "$lifecycle_log"
    printf 'Swift %s: %s; lifecycle %s: %s\n' "$1" "$swift_status" "$3" "$lifecycle_status"
    if (( swift_status != 0 )); then exit "$swift_status"; fi
    exit "$lifecycle_status"
fi

if (( $# > 0 )); then
    swift_only=false
    if [[ $# == 2 && $1 == --swift-only ]]; then
        swift_only=true
        shift
    fi
    case "$#:$1" in
        1:DoorayBoardCoreTests|1:DoorayBoardAdaptersTests|1:DoorayBoardUITests)
            shard=$1
            ;;
        *)
            echo "Usage: $0 [DoorayBoardCoreTests|DoorayBoardAdaptersTests|DoorayBoardUITests]" >&2
            exit 2
            ;;
    esac

    if [[ $swift_only == false && $shard == DoorayBoardCoreTests ]]; then
        /bin/bash ./test-checks.sh lint
    fi

    test_log=$(mktemp)
    trap 'rm -f "$test_log"' EXIT
    echo "Building and running $shard with -warnings-as-errors..."
    test=(swift test --scratch-path "$PWD/.build/test-shards/$shard" -Xswiftc -warnings-as-errors)
    if [[ ${GITHUB_ACTIONS:-} == true ]]; then
        test+=(--disable-index-store)
        if [[ ${CI_TEST_PRODUCTS_READY:-} == true ]]; then
            echo "Running $shard from matching compiled test products."
            test+=(--skip-build)
        fi
    fi
    (
        unset SWIFTPM_BUILD_DIR
        DOORAY_BOARD_TEST_SHARD=$shard "${test[@]}"
    ) 2>&1 | tee "$test_log"

    # SwiftPM can exit zero for an empty test run. All shards use Swift
    # Testing, and UI additionally contains XCTest cases.
    if ! grep -Eq 'Test run with [1-9][0-9]* tests? ' "$test_log" ||
       { [[ $shard == DoorayBoardUITests ]] && ! grep -Eq 'Executed [1-9][0-9]* tests?,' "$test_log"; }; then
        echo "Error: $shard did not run tests in all expected test runners." >&2
        exit 1
    fi

    if [[ $swift_only == true ]]; then exit 0; fi
    case $shard in
        DoorayBoardCoreTests) /bin/bash ./test-checks.sh invariants ;;
        DoorayBoardAdaptersTests) /bin/bash Tests/Fixtures/test-updater-bundle-version.sh ;;
        DoorayBoardUITests) /bin/bash Tests/test-voiceover-focus.sh ;;
    esac

    echo "$shard checks and automated tests passed."
    exit 0
fi

unset DOORAY_BOARD_TEST_SHARD

echo "1/4 Linting shell scripts..."
/bin/bash ./test-checks.sh lint

echo "2/4 Building SwiftPM products and tests with -warnings-as-errors..."
build=(swift build --build-tests -Xswiftc -warnings-as-errors)
if [[ ${GITHUB_ACTIONS:-} == true ]]; then
    build+=(--disable-index-store)
fi
"${build[@]}"

echo "3/4 Running regression tests (Core, Adapters, UI, accessibility focus)..."
swift test --skip-build
/bin/bash Tests/test-voiceover-focus.sh
/bin/bash Tests/Fixtures/test-updater-bundle-version.sh

echo "4/4 Checking static & architectural invariants..."
/bin/bash ./test-checks.sh invariants

echo "All checks and automated tests passed."
