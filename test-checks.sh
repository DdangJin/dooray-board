#!/bin/bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"

# Shared by the full test driver and the compiler-free scanner fixtures.
scripts=(build.sh install-launchagent.sh launchagent-common.sh lifecycle-paths.sh setup-signing-cert.sh uninstall.sh
         test-lifecycle.sh test-lifecycle-build.sh package-dmg.sh signing-identity.sh bump-version.sh check-docs.sh test-docs.sh
         Tests/test-cli-diagnostics.sh Tests/test-signing-setup-race.sh Tests/test-voiceover-focus.sh
         Tests/Fixtures/test-updater-bundle-version.sh .githooks/commit-msg)
mode=${1:-}
case $mode in
    lint)
        for script in test.sh test-checks.sh "${scripts[@]}"; do
            /bin/bash -n "$script"
        done
        exit 0 ;;
    invariants|scanner-fixtures) ;;
    *) echo "Usage: $0 {lint|invariants|scanner-fixtures}" >&2; exit 2 ;;
esac

strip_swift_comments() {
    local target=$1 expectation=$2 scanner='
        use strict;
        use warnings;
        use Encode qw(decode FB_QUIET);
        my $expectation = shift @ARGV;

        # Swift identifier-head and identifier-character are scalar ranges,
        # not ASCII word characters or Unicode letter categories. Keep their
        # boundaries distinct from the slash-led operator alphabet.
        my $supplementary = join "", map { chr($_ << 16) . "-" . chr(($_ << 16) + 0xfffd) } 1..14;
        my $identifier_head = qr{[
            A-Z a-z _
            \x{00a8} \x{00aa} \x{00ad} \x{00af} \x{00b2}-\x{00b5} \x{00b7}-\x{00ba} \x{00bc}-\x{00be}
            \x{00c0}-\x{00d6} \x{00d8}-\x{00f6} \x{00f8}-\x{02ff}
            \x{0370}-\x{167f} \x{1681}-\x{180d} \x{180f}-\x{1dbf} \x{1e00}-\x{1fff}
            \x{200b}-\x{200d} \x{202a}-\x{202e} \x{203f}-\x{2040} \x{2054} \x{2060}-\x{20cf}
            \x{2100}-\x{218f} \x{2460}-\x{24ff} \x{2776}-\x{2793} \x{2c00}-\x{2dff} \x{2e80}-\x{2fff}
            \x{3004}-\x{3007} \x{3021}-\x{302f} \x{3031}-\x{303f} \x{3040}-\x{d7ff}
            \x{f900}-\x{fd3d} \x{fd40}-\x{fdcf} \x{fdf0}-\x{fe1f} \x{fe30}-\x{fe44} \x{fe47}-\x{fffd}
            $supplementary
        ]}xx;
        my $identifier_char = qr{$identifier_head|[\x{0300}-\x{036f}\x{1dc0}-\x{1dff}\x{20d0}-\x{20ff}\x{fe20}-\x{fe2f}]};
        my $utf8_scalar = qr{[\xc2-\xdf][\x80-\xbf]|[\xe0-\xef][\x80-\xbf]{2}|[\xf0-\xf4][\x80-\xbf]{3}};
        my %expression_keyword = map { $_ => 1 } qw(if in try case await catch guard throw where while return switch);
        my %spaced_expression_keyword = map { $_ => 1 } qw(yield repeat each);

        # Swift operator-character includes operator-head and these extra
        # combining/variation scalars. Dot can only continue a dot-led operator.
        my $unicode_operator_char = qr{[
            \x{00a1}-\x{00a7} \x{00a9} \x{00ab}-\x{00ac} \x{00ae} \x{00b0}-\x{00b1} \x{00b6} \x{00bb} \x{00bf}
            \x{00d7} \x{00f7} \x{2016}-\x{2017} \x{2020}-\x{2027} \x{2030}-\x{203e} \x{2041}-\x{2053} \x{2055}-\x{205e}
            \x{2190}-\x{23ff} \x{2500}-\x{2775} \x{2794}-\x{2bff} \x{2e00}-\x{2e7f}
            \x{3001}-\x{3003} \x{3008}-\x{3020} \x{3030}
            \x{0300}-\x{036f} \x{1dc0}-\x{1dff} \x{20d0}-\x{20ff} \x{fe00}-\x{fe0f} \x{fe20}-\x{fe2f} \x{e0100}-\x{e01ef}
        ]}xx;
        my $ascii_operator_run = qr{(?:(?!/[*/])[-/=+!*%<>&|^?~])++};
        my $right_separator = qr{(?=\s|[),;\}\]]|/[*/]|\z)};
        # Operand starters are lookahead only: leave quotes and delimiters to
        # the normal lexer, and do not include a slash or a bare pound sign.
        my $prefix_operand = qr/(?=[a-zA-Z0-9_(\[\{\$`".\\]|#(?:#*"|[a-zA-Z_]))/;

        # Decode only candidate scalars; pos and comment spans stay in bytes.
        sub consume_swift_slash_operator {
            my ($source) = @_;
            $$source =~ m{\G/$ascii_operator_run?}gc;
            while ($$source =~ /\G($utf8_scalar)/gc) {
                my $scalar = $1;
                my $start = pos($$source) - length($scalar);
                unless (decode("UTF-8", $scalar, FB_QUIET) =~ /$unicode_operator_char/) {
                    pos($$source) = $start;
                    last;
                }
                # A comment opener separates tokens, including after Unicode.
                $$source =~ /\G$ascii_operator_run/gc;
            }
        }

        sub swift_identifier_ends_at {
            my ($source, $end) = @_;
            return 0 unless $end;
            my $last = substr($$source, $end - 1, 1);
            return 1 if $last =~ /[a-zA-Z0-9_]/;
            return 0 unless $last =~ /[\x80-\xbf]/;
            my $width = $end < 4 ? $end : 4;
            my ($scalar) = substr($$source, $end - $width, $width) =~ /($utf8_scalar)\z/;
            return defined $scalar && decode("UTF-8", $scalar, FB_QUIET) =~ /$identifier_char/;
        }

        sub swift_unicode_identifier_starts_at {
            my ($source, $start) = @_;
            my ($scalar) = substr($$source, $start, 4) =~ /\A($utf8_scalar)/;
            return defined $scalar && decode("UTF-8", $scalar, FB_QUIET) =~ /$identifier_head/;
        }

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
            return 0 unless $left && (substr($$source, $left - 1, 1) =~ /[)\]"`]/ ||
                                      swift_identifier_ends_at($source, $left));
            my $attached = $left == $slash;
            my $width = $left < 6 ? $left : 6; # Longest expression-introducing keyword.
            my ($word) = substr($$source, $left - $width, $width) =~ /([a-z]{2,6})\z/;
            if (defined $word && ($expression_keyword{$word} || (!$attached && $spaced_expression_keyword{$word}))) {
                my $start = $left - length($word);
                return 0 unless $start && (substr($$source, $start - 1, 1) eq "." ||
                                           swift_identifier_ends_at($source, $start));
            }
            consume_swift_slash_operator($source);
            return 1 if $attached || $$source =~ /\G$right_separator/gc;
            pos($$source) = $slash;
            return 0;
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
                    consume_swift_slash_operator($source);
                    next if $$source =~ /\G(?:$right_separator|$prefix_operand)/gc;
                    my $start = pos($$source);
                    ++$start if substr($$source, $start, 1) eq "#"; # Macro identifier.
                    next if swift_unicode_identifier_starts_at($source, $start);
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
            # Use the same Swift line boundaries for comment spans and the
            # apparent line-comment cutoff, including CR-only source files.
            $source =~ s/\r\n?/\n/g;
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
                # A comment can separate import tokens, including across lines.
                # Selective imports name the declaration kind before the module.
                $masked =~ s/\bimport\s+(?:(?:typealias|struct|class|enum|protocol|let|var|func|operator)\s+)?`?/import /g;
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

check_source_safety() {
    check_swift Sources 'SQLITE_OPEN_READWRITE' absent 'Forbidden SQLITE_OPEN_READWRITE found in Sources/'
    check_swift Sources 'makeKeyAndOrderFront' absent 'Forbidden makeKeyAndOrderFront found in Sources/'
}

check_core_purity() {
    check_swift Sources/DoorayBoardCore \
        'import AppKit|import Carbon|import SQLite3|import SwiftUI|UserDefaults\.standard|Date\(\)|Date\.now|Date\(timeIntervalSinceNow:|CFAbsoluteTimeGetCurrent|NSDate\(|RunLoop|Preferences\.shared' \
        absent 'DoorayBoardCore purity invariant violated'
}

check_panel_sharing() {
    check_swift Sources/DoorayBoardUI/QuickControlPanel.swift 'sharingType' \
        present 'QuickControlPanel.swift must enforce window sharingType for screen-sharing protection'
}

# Lifecycle lexer regressions exercise these production checks on synthetic
# Swift files. The normal invariants command always checks the entire tree.
if [[ $mode == scanner-fixtures ]]; then
    check_source_safety
    check_core_purity
    check_panel_sharing
    exit 0
fi

legacy_file=$(find Sources -maxdepth 1 -name '*.swift' -print -quit)
if [[ -n $legacy_file ]]; then
    echo "FAIL: Legacy root Sources/*.swift files must not exist" >&2
    find Sources -maxdepth 1 -name '*.swift' >&2
    exit 1
fi
check_source_safety
# A failed read is not evidence of a clean input. Never echo rejected content into CI.
check_tree() {
    local pattern=$1 message=$2 result=0
    grep -rE "$pattern" Sources Tests Package.swift README.md docs AGENTS.md GLOSSARY.md \
        "${scripts[@]}" .github/workflows ci >/dev/null || result=$?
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
check_core_purity
check_swift Sources/DoorayBoardAdapters 'Preferences\.shared|import SwiftUI' \
    absent 'DoorayBoardAdapters architectural invariant violated'
check_swift Sources/DoorayBoardUI \
    'import DoorayBoardAdapters|import SQLite3|import SwiftUI|Preferences\.shared|NSApp\.activate' \
    absent 'DoorayBoardUI architectural invariant violated'
check_swift Tests/DoorayBoardCoreTests 'RunLoop|UserDefaults\.standard|Preferences\.shared|import AppKit' \
    absent 'DoorayBoardCoreTests determinism invariant violated'
check_panel_sharing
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
/bin/bash ./bump-version.sh --check
