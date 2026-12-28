#!/bin/bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"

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
