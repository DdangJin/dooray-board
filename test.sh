#!/bin/bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"

echo "1/4 Linting shell scripts..."
/bin/bash ./test-checks.sh lint

echo "2/4 Building SwiftPM targets with -warnings-as-errors..."
swift build -Xswiftc -warnings-as-errors

echo "3/4 Running regression tests (Core, Adapters, UI, accessibility focus)..."
swift test -Xswiftc -warnings-as-errors
/bin/bash Tests/test-voiceover-focus.sh
/bin/bash Tests/Fixtures/test-updater-bundle-version.sh

echo "4/4 Checking static & architectural invariants..."
/bin/bash ./test-checks.sh invariants

echo "All checks and automated tests passed."
