#!/bin/bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"

if (( $# > 0 )); then
    case "$#:$1" in
        1:DoorayBoardCoreTests|1:DoorayBoardAdaptersTests|1:DoorayBoardUITests)
            shard=$1
            ;;
        *)
            echo "Usage: $0 [DoorayBoardCoreTests|DoorayBoardAdaptersTests|DoorayBoardUITests]" >&2
            exit 2
            ;;
    esac

    if [[ $shard == DoorayBoardCoreTests ]]; then
        /bin/bash ./test-checks.sh lint
    fi

    test_log=$(mktemp)
    trap 'rm -f "$test_log"' EXIT
    echo "Building and running $shard with -warnings-as-errors..."
    test=(swift test --scratch-path "$PWD/.build/test-shards/$shard" -Xswiftc -warnings-as-errors)
    if [[ ${GITHUB_ACTIONS:-} == true ]]; then
        test+=(--disable-index-store)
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
