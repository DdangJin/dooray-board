#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

SWIFTPM_ONLY=0
if [[ "${1:-}" == "--swiftpm-only" ]]; then
    SWIFTPM_ONLY=1
fi

strip_swift_comments() {
    local target="$1"
    if [[ -d "$target" ]]; then
        while IFS= read -r -d '' file; do
            sed 's|//.*||' "$file"
        done < <(find "$target" -name '*.swift' -print0)
    elif [[ -f "$target" ]]; then
        sed 's|//.*||' "$target"
    fi
}

echo "1/6 Linting shell scripts..."
bash -n build.sh install-launchagent.sh setup-signing-cert.sh uninstall.sh test.sh

if [[ "$SWIFTPM_ONLY" -eq 0 ]]; then
    echo "2/6 Typechecking legacy production target..."
    swiftc -typecheck -warnings-as-errors Sources/*.swift -framework AppKit -framework Foundation -framework Carbon -lsqlite3

    TMP_BIN="$(mktemp -t doorayboard-tests)"
    trap 'rm -f "$TMP_BIN"' EXIT

    echo "3/6 Compiling & running legacy automated test suite..."
    swiftc -DDOORAYBOARD_TESTING -warnings-as-errors Sources/*.swift Tests/DoorayBoardTests.swift \
        -framework AppKit -framework Foundation -framework Carbon -lsqlite3 -o "$TMP_BIN"
    "$TMP_BIN"
else
    echo "2/6 Skipping legacy typecheck (--swiftpm-only)"
    echo "3/6 Skipping legacy test suite (--swiftpm-only)"
fi

echo "4/6 Building SwiftPM targets with -warnings-as-errors..."
swift build -Xswiftc -warnings-as-errors

echo "5/6 Running SwiftPM Full TDD suite (Core, Adapters, UI)..."
swift test -Xswiftc -warnings-as-errors

echo "6/6 Checking static & architectural invariants..."
if strip_swift_comments Sources | grep -n "SQLITE_OPEN_READWRITE" >/dev/null 2>&1; then
    echo "FAIL: Forbidden SQLITE_OPEN_READWRITE found in Sources/" >&2
    exit 1
fi
if strip_swift_comments Sources | grep -n "makeKeyAndOrderFront" >/dev/null 2>&1; then
    echo "FAIL: Forbidden makeKeyAndOrderFront found in Sources/" >&2
    exit 1
fi
if grep -rnE "홍동진|nhnent|nhn\.com|payco|toast\.com" Sources Tests Package.swift README.md docs AGENTS.md GLOSSARY.md build.sh install-launchagent.sh setup-signing-cert.sh uninstall.sh >/dev/null 2>&1; then
    echo "FAIL: Potential PII or internal domain leaked" >&2
    exit 1
fi
if grep -rnE "[0-9]+방|누적 방" Sources Tests Package.swift README.md docs AGENTS.md GLOSSARY.md build.sh install-launchagent.sh setup-signing-cert.sh uninstall.sh >/dev/null 2>&1; then
    echo "FAIL: Awkward Korean counter copy detected" >&2
    exit 1
fi
if strip_swift_comments Package.swift | grep -nE "\.package\(" >/dev/null 2>&1; then
    echo "FAIL: External SwiftPM dependencies are forbidden in Package.swift" >&2
    exit 1
fi
if strip_swift_comments Sources/DoorayBoardCore | grep -nE "import AppKit|import Carbon|import SQLite3|import SwiftUI|UserDefaults\.standard|Date\(\)|RunLoop|Preferences\.shared" >/dev/null 2>&1; then
    echo "FAIL: DoorayBoardCore purity invariant violated" >&2
    exit 1
fi
if strip_swift_comments Sources/DoorayBoardAdapters | grep -nE "Preferences\.shared|import SwiftUI" >/dev/null 2>&1; then
    echo "FAIL: DoorayBoardAdapters architectural invariant violated" >&2
    exit 1
fi
if strip_swift_comments Sources/DoorayBoardUI | grep -nE "import DoorayBoardAdapters|import SQLite3|import SwiftUI|Preferences\.shared|NSApp\.activate" >/dev/null 2>&1; then
    echo "FAIL: DoorayBoardUI architectural invariant violated" >&2
    exit 1
fi
if strip_swift_comments Tests/DoorayBoardCoreTests | grep -nE "RunLoop|UserDefaults\.standard|Preferences\.shared|import AppKit" >/dev/null 2>&1; then
    echo "FAIL: DoorayBoardCoreTests determinism invariant violated" >&2
    exit 1
fi

echo "All checks and automated tests passed."
