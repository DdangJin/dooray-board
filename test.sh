#!/usr/bin/env bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"

strip_swift_comments() {
    local target=$1 expectation=$2 scanner='
        use strict;
        use warnings;
        my $expectation = shift @ARGV;
        # Consume a complete ASCII slash-led operator, never the start of a
        # following comment. In Swift a comment also separates operator tokens.
        my $slash_operator = qr{/(?:(?!/[*/])[-/=+!*%<>&|^?~])*+};
        my $right_separator = qr{(?=\s|[),;\}\]]|/[*/]|\z)};

        sub swift_infix_slash {
            my ($source, $comments) = @_;
            my $slash = pos($$source);
            my $left = $slash;
            my $comment = $#$comments;
            while ($left > 0) {
                if (substr($$source, $left - 1, 1) =~ /[ \t]/) {
                    --$left;
                } elsif ($comment >= 0 &&
                         $comments->[$comment][0] + $comments->[$comment][1] == $left) {
                    my $start = $comments->[$comment--][0];
                    my $newline = index($$source, "\n", $start);
                    last if $newline >= 0 && $newline < $left;
                    $left = $start;
                } else {
                    last;
                }
            }
            pos($$source) = $left;
            my $after_operand = $$source =~ m{\G
                (?<=[a-zA-Z0-9_)\]"])
                (?<!(?<![\w.])(?:if|in))
                (?<!(?<![\w.])try)
                (?<!(?<![\w.])case)
                (?<!(?<![\w.])(?:await|catch|guard|throw|where|while))
                (?<!(?<![\w.])(?:return|switch))
            }gcx;
            my $attached = $left == $slash;
            my $introduces_expression = !$attached && $$source =~ m{\G
                (?:(?<=(?<![\w.])yield)|(?<=(?<![\w.])repeat)|(?<=(?<![\w.])each))
            }gcx;
            pos($$source) = $slash;
            return $after_operand && !$introduces_expression &&
                   ($attached ? $$source =~ /\G$slash_operator/gc
                              : $$source =~ /\G$slash_operator$right_separator/gc);
        }

        sub swift_comments {
            my ($source) = @_;
            return if index($$source, "/*") < 0 && index($$source, "//") < 0;
            my @context = ("");
            my @comments;
            while ((pos($$source) // 0) < length($$source)) {
                if (ref $context[-1]) {
                    my ($close, $escape) = @{$context[-1]};
                    if ($$source =~ /\G\Q$close\E/gc) {
                        pop @context;
                    } elsif ($$source =~ /\G\Q$escape\E\(/gc) {
                        push @context, ")";
                    } elsif ($$source !~ /\G\Q$escape\E./gcs) {
                        $$source =~ /\G(?:[^"\\]+|.)/gcs;
                    }
                } elsif ($$source =~ m{\G/\*}gc) {
                    my ($start, $depth) = ($-[0], 1);
                    while ($depth && $$source =~ m{\G(/\*|\*/|[^*/]+|[*/])}gc) {
                        ++$depth if $1 eq "/*";
                        --$depth if $1 eq "*/";
                    }
                    last if $depth;
                    push @comments, [$start, pos($$source) - $start];
                } elsif ($$source =~ m{\G//[^\n]*}gc) {
                    push @comments, [$-[0], $+[0] - $-[0]];
                } elsif ($$source =~ /\G(#+)?("""|")/gc) {
                    my $pounds = $1 // "";
                    push @context, [$2 . $pounds, "\\" . $pounds];
                } elsif ($$source =~ /\G\(/gc) {
                    push @context, ")" if $context[-1] eq ")";
                } elsif ($$source =~ /\G\)/gc) {
                    pop @context if $context[-1] eq ")";
                } elsif ($$source =~ m{\G(#+)/}gc) {
                    # Extended regexes may span lines and contain bare slashes.
                    my $pounds = $1;
                    last unless $$source =~ m{\G(?:\\.|[^/\\]++|/(?!\Q$pounds\E))*+/\Q$pounds\E}gcs;
                } elsif ($$source =~ m{\G(?=/)}gc) {
                    # A slash bound to an operand, or a spaced infix operator,
                    # takes precedence over a would-be regex ending in its RHS.
                    next if swift_infix_slash($source, \@comments);
                    # A bare literal has no unescaped edge spaces or newline.
                    # Do not use a comment opener to close a candidate literal.
                    next if $$source =~ m{\G/(?=\S)(?:\\[^\r\n]|[^\s/\\]++|[^\S\r\n](?!/))*+/(?![*/])}gc;
                    # With no closing delimiter, accept an operator at a token
                    # boundary or attached to the start of a prefix operand.
                    next if $$source =~ /\G$slash_operator(?:$right_separator|(?=[a-zA-Z0-9_(]))/gc;
                    last;
                } else {
                    $$source =~ m{\G(?:[^/"#()]+|.)}gcs;
                }
            }
            return @comments;
        }

        for my $path (@ARGV) {
            open my $file, "<", $path or die "Cannot read Swift source: $!\n";
            my $source = do { local $/; local $! = 0; my $text = <$file>;
                              die "Cannot read Swift source: $!\n" if $!;
                              $text // "" };
            close $file or die "Cannot close Swift source: $!\n";
            my @comments = swift_comments(\$source);
            my $masked = $source;
            for my $comment (@comments) {
                my ($start, $length) = @$comment;
                substr($masked, $start, $length) =~ s/[^\r\n]/ /g;
            }
            if ($expectation eq "present") {
                # Comment masking must not newly credit any required token
                # beyond the first apparent line comment in the original.
                pos($source) = 0;
                while ($source =~ /([^\n]*)(\n|\z)/g) {
                    my ($start, $length, $newline) = ($-[1], $+[1] - $-[1], $2);
                    my $comment = index($1, "//");
                    $length = $comment if $comment >= 0;
                    print substr($masked, $start, $length), $newline;
                }
            } else {
                print $masked;
            }
        }'
    if [[ -d $target ]]; then
        find "$target" -name '*.swift' -exec /usr/bin/perl -e "$scanner" -- "$expectation" {} +
    elif [[ -f $target ]]; then
        /usr/bin/perl -e "$scanner" -- "$expectation" "$target"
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
scripts=(build.sh install-launchagent.sh launchagent-common.sh lifecycle-paths.sh setup-signing-cert.sh uninstall.sh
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
