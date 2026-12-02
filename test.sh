#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

echo "1/4 Linting shell scripts..."
bash -n build.sh install-launchagent.sh setup-signing-cert.sh uninstall.sh test.sh

echo "2/4 Typechecking production target..."
swiftc -typecheck -warnings-as-errors Sources/main.swift -framework AppKit -framework Foundation -framework Carbon -lsqlite3

TMP_BIN="$(mktemp -t doorayboard-tests)"
trap 'rm -f "$TMP_BIN"' EXIT

echo "3/4 Compiling & running automated test suite..."
swiftc -DDOORAYBOARD_TESTING -warnings-as-errors Sources/main.swift Tests/DoorayBoardTests.swift \
    -framework AppKit -framework Foundation -framework Carbon -lsqlite3 -o "$TMP_BIN"
"$TMP_BIN"

echo "4/4 Checking static invariants..."
if grep -rn "SQLITE_OPEN_READWRITE" Sources/main.swift >/dev/null 2>&1; then
    echo "FAIL: Forbidden SQLITE_OPEN_READWRITE found in Sources/main.swift" >&2
    exit 1
fi
if grep -rn "makeKeyAndOrderFront" Sources/main.swift >/dev/null 2>&1; then
    echo "FAIL: Forbidden makeKeyAndOrderFront found in Sources/main.swift" >&2
    exit 1
fi
if grep -rnE "홍동진|nhnent|nhn\.com|payco|toast\.com" Sources Tests README.md docs AGENTS.md build.sh install-launchagent.sh setup-signing-cert.sh uninstall.sh >/dev/null 2>&1; then
    echo "FAIL: Potential PII or internal domain leaked" >&2
    exit 1
fi
if grep -rnE "[0-9]+방|누적 방" Sources Tests README.md docs build.sh install-launchagent.sh setup-signing-cert.sh uninstall.sh >/dev/null 2>&1; then
    echo "FAIL: Awkward Korean counter copy detected" >&2
    exit 1
fi

echo "All checks and automated tests passed."
