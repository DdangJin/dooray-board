#!/usr/bin/env bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"

strip_swift_comments() {
    local target=$1 expectation=$2 expression
    if [[ $expectation == absent ]]; then
        # Skip quoted text when looking for a comment. Keep ambiguous lines
        # with interpolation (including raw strings) rather than hiding code.
        expression='/\\#*\(/!s~^(([^"/]|/[^"/]|"([^"\\]|\\.)*")*)//.*~\1~'
    else
        # For required constructs, only count matches before any //.
        expression='s|//.*||'
    fi
    if [[ -d $target ]]; then
        find "$target" -name '*.swift' -exec sed -E "$expression" {} +
    elif [[ -f $target ]]; then
        sed -E "$expression" "$target"
    else
        return 1
    fi
}

check_swift() {
    local target=$1 pattern=$2 expectation=$3 message=$4
    local -a status=(0 0)
    strip_swift_comments "$target" "$expectation" | grep -E -- "$pattern" >/dev/null || status=("${PIPESTATUS[@]}")
    if (( status[0] != 0 || status[1] > 1 )); then
        echo "FAIL: Could not scan Swift source in $target" >&2
        exit 1
    fi
    if [[ $expectation == present && ${status[1]} == 1 || $expectation == absent && ${status[1]} == 0 ]]; then
        echo "FAIL: $message" >&2
        exit 1
    fi
}

echo "1/4 Linting shell scripts..."
scripts=(build.sh install-launchagent.sh launchagent-common.sh setup-signing-cert.sh uninstall.sh
         test-lifecycle.sh test-lifecycle-build.sh package-dmg.sh bump-version.sh check-docs.sh test-docs.sh
         Tests/test-cli-diagnostics.sh Tests/test-voiceover-focus.sh Tests/Fixtures/test-updater-bundle-version.sh .githooks/commit-msg)
for script in test.sh "${scripts[@]}"; do
    bash -n "$script"
done

echo "2/4 Building SwiftPM targets with -warnings-as-errors..."
swift build -Xswiftc -warnings-as-errors

echo "3/4 Running regression tests (Core, Adapters, UI, accessibility focus)..."
swift test -Xswiftc -warnings-as-errors
./Tests/test-voiceover-focus.sh
/bin/bash Tests/Fixtures/test-updater-bundle-version.sh

echo "4/4 Checking static & architectural invariants..."
legacy_file=$(find Sources -maxdepth 1 -name '*.swift' -print -quit)
if [[ -n $legacy_file ]]; then
    echo "FAIL: Legacy root Sources/*.swift files must not exist" >&2
    find Sources -maxdepth 1 -name '*.swift' >&2
    exit 1
fi
check_swift Sources 'SQLITE_OPEN_READWRITE' absent 'Forbidden SQLITE_OPEN_READWRITE found in Sources/'
check_swift Sources 'makeKeyAndOrderFront' absent 'Forbidden makeKeyAndOrderFront found in Sources/'
# A failed read is not evidence of a clean input. Never echo rejected content into CI.
check_tree() {
    local pattern=$1 message=$2 result=0
    grep -rE "$pattern" Sources Tests Package.swift README.md docs AGENTS.md GLOSSARY.md \
        "${scripts[@]}" .github/workflows >/dev/null || result=$?
    case $result in
        1) return 0 ;;
        0) echo "FAIL: $message" >&2 ;;
        *) echo "FAIL: Could not read all inputs for $message" >&2 ;;
    esac
    exit 1
}
check_tree '홍동진|nhnent|nhn\.com|payco|toast\.com' 'Potential PII or internal domain leaked'
check_tree '[0-9]+방|누적 방' 'Awkward Korean counter copy detected'

hosts=$(grep -rohE 'https?://[A-Za-z0-9._-]+' Sources Tests || [[ $? == 1 ]])
if [[ -n $hosts ]]; then
    status=0
    grep -viE '^https?://([a-z0-9-]+\.)*(example\.dooray\.com|example\.com|example\.invalid|localhost|github\.com|api\.github\.com|objects\.githubusercontent\.com|release-assets\.githubusercontent\.com)$' <<< "$hosts" >/dev/null || status=$?
    if [[ $status != 1 ]]; then
        echo "FAIL: URL host validation failed in Sources/ or Tests/" >&2
        exit 1
    fi
fi
check_swift Package.swift '\.package\(' absent 'External SwiftPM dependencies are forbidden in Package.swift'
check_swift Sources/DoorayBoardCore \
    'import AppKit|import Carbon|import SQLite3|import SwiftUI|UserDefaults\.standard|Date\(\)|RunLoop|Preferences\.shared' \
    absent 'DoorayBoardCore purity invariant violated'
check_swift Sources/DoorayBoardAdapters 'Preferences\.shared|import SwiftUI' \
    absent 'DoorayBoardAdapters architectural invariant violated'
check_swift Sources/DoorayBoardUI \
    'import DoorayBoardAdapters|import SQLite3|import SwiftUI|Preferences\.shared|NSApp\.activate' \
    absent 'DoorayBoardUI architectural invariant violated'
check_swift Tests/DoorayBoardCoreTests 'RunLoop|UserDefaults\.standard|Preferences\.shared|import AppKit' \
    absent 'DoorayBoardCoreTests determinism invariant violated'
check_swift Sources/DoorayBoardUI/QuickControlPanel.swift 'sharingType' \
    present 'QuickControlPanel.swift must enforce window sharingType for screen-sharing protection'
check_swift Sources '✕ |↩ ' absent 'Literal glyph prefix ("✕ " or "↩ ") found in Sources/; use SF Symbols instead'
check_swift Sources/DoorayBoardUI/SettingsWindowController.swift '"eye\.slash"' \
    absent 'SettingsWindowController Tab 2 must use bell.slash.fill instead of eye.slash'
check_swift Sources/DoorayBoard/AppDelegate.swift 'customStartMinute:' \
    present 'AppDelegate must pass customStartMinute: to QuietHoursOption.nextTransitionDate'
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
./bump-version.sh --check

echo "All checks and automated tests passed."
