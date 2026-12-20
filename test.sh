#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR"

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

echo "1/4 Linting shell scripts..."
for script in build.sh install-launchagent.sh launchagent-common.sh setup-signing-cert.sh uninstall.sh test.sh test-lifecycle.sh package-dmg.sh bump-version.sh; do
    bash -n "$script"
done

echo "2/4 Building SwiftPM targets with -warnings-as-errors..."
swift build -Xswiftc -warnings-as-errors

echo "3/4 Running SwiftPM Full TDD suite (Core, Adapters, UI)..."
swift test -Xswiftc -warnings-as-errors

echo "4/4 Checking static & architectural invariants..."
if find Sources -maxdepth 1 -name '*.swift' -print -quit | grep -q .; then
    echo "FAIL: Legacy root Sources/*.swift files must not exist" >&2
    find Sources -maxdepth 1 -name '*.swift' >&2
    exit 1
fi
if strip_swift_comments Sources | grep -n "SQLITE_OPEN_READWRITE" >/dev/null 2>&1; then
    echo "FAIL: Forbidden SQLITE_OPEN_READWRITE found in Sources/" >&2
    exit 1
fi
if strip_swift_comments Sources | grep -n "makeKeyAndOrderFront" >/dev/null 2>&1; then
    echo "FAIL: Forbidden makeKeyAndOrderFront found in Sources/" >&2
    exit 1
fi
if grep -rnE "홍동진|nhnent|nhn\.com|payco|toast\.com" Sources Tests Package.swift README.md docs AGENTS.md GLOSSARY.md build.sh install-launchagent.sh setup-signing-cert.sh uninstall.sh package-dmg.sh bump-version.sh >/dev/null 2>&1; then
    echo "FAIL: Potential PII or internal domain leaked" >&2
    exit 1
fi
bad_urls="$(grep -rohE "https?://[A-Za-z0-9._-]+" Sources Tests | grep -viE "^https?://([a-z0-9-]+\.)*(example\.dooray\.com|example\.com|example\.invalid|localhost|github\.com|api\.github\.com|objects\.githubusercontent\.com|release-assets\.githubusercontent\.com)$" || true)"
if [[ -n "$bad_urls" ]]; then
    echo "FAIL: Non-placeholder URL host found in Sources/ or Tests/:" >&2
    echo "$bad_urls" >&2
    exit 1
fi
if grep -rnE "[0-9]+방|누적 방" Sources Tests Package.swift README.md docs AGENTS.md GLOSSARY.md build.sh install-launchagent.sh setup-signing-cert.sh uninstall.sh package-dmg.sh bump-version.sh >/dev/null 2>&1; then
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
if ! strip_swift_comments Sources/DoorayBoardUI/QuickControlPanel.swift | grep -n "sharingType" >/dev/null 2>&1; then
    echo "FAIL: QuickControlPanel.swift must enforce window sharingType for screen-sharing protection" >&2
    exit 1
fi
if strip_swift_comments Sources | grep -nE "✕ |↩ " >/dev/null 2>&1; then
    echo "FAIL: Literal glyph prefix (\"✕ \" or \"↩ \") found in Sources/; use SF Symbols instead" >&2
    exit 1
fi
if strip_swift_comments Sources/DoorayBoardUI/SettingsWindowController.swift | grep -n '"eye\.slash"' >/dev/null 2>&1; then
    echo "FAIL: SettingsWindowController Tab 2 must use bell.slash.fill instead of eye.slash" >&2
    exit 1
fi
if ! strip_swift_comments Sources/DoorayBoard/AppDelegate.swift | grep -n "customStartMinute:" >/dev/null 2>&1; then
    echo "FAIL: AppDelegate must pass customStartMinute: to QuietHoursOption.nextTransitionDate" >&2
    exit 1
fi
for contract_test in \
    Tests/DoorayBoardCoreTests/ThreadAndParityContractTests.swift \
    Tests/DoorayBoardAdaptersTests/ThreadAndAdapterResilienceTests.swift \
    Tests/DoorayBoardUITests/EndToEndContractTests.swift
do
    if [[ ! -s "$contract_test" ]]; then
        echo "FAIL: Required contract test suite missing or empty: $contract_test" >&2
        exit 1
    fi
done
"$SCRIPT_DIR/bump-version.sh" --check

echo "All checks and automated tests passed."
