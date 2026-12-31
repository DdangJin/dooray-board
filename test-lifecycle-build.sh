#!/bin/bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -P -- "${script_path%/*}/"
ROOT=$PWD
sandbox=$(mktemp -d)
sandbox=$(cd "$sandbox" && pwd -P)
trap '/bin/rm -rf "$sandbox"' EXIT
export sandbox HOME="$sandbox/home" PATH="$sandbox/bin:/usr/bin:/bin" SIGN_IDENTITY=-
unset CDPATH SWIFTPM_BUILD_DIR
cd "$sandbox"
mkdir -p bin home first second caller search
source_with_newline="$sandbox/source with space"$'\n'
for source in "$sandbox/source-a" "$sandbox/source-b" "$source_with_newline"; do
    mkdir -p "$source/Sources/DoorayBoardCore"
    cp "$ROOT/"{build.sh,signing-identity.sh,install-launchagent.sh,launchagent-common.sh} "$source/"
    sed 's|/usr/bin/ruby|ruby|' "$ROOT/lifecycle-paths.sh" > "$source/lifecycle-paths.sh"
    cp "$ROOT/Sources/DoorayBoardCore/DomainModels.swift" "$source/Sources/DoorayBoardCore/"
done
sed 's|/usr/bin/openssl|${sandbox}/read-only-bin/openssl|g' "$ROOT/setup-signing-cert.sh" > source-a/setup-signing-cert.sh

cat > bin/swift <<'STUB'
#!/bin/bash
set -eu
[[ $1 == build && $2 == --package-path && $3 == "$sandbox/"* && -d $3/Sources ]]
source=$3
shift 3
scratch=
show=false
while [[ $# != 0 ]]; do
    case $1 in
        --scratch-path) scratch=$2; shift ;;
        --show-bin-path) show=true ;;
    esac
    shift
done
release=${SWIFTPM_BUILD_DIR:-${fixture_release:-$sandbox/$writer}}
if [[ -n $scratch && -z ${SWIFTPM_BUILD_DIR:-} ]]; then
    [[ $scratch == "$sandbox/"* ]] || exit 90
    release="$scratch/Products/Release${fixture_bin_suffix:-}"
fi
if $show; then
    if [[ $scenario == shared-artifact* && $writer == first ]]; then
        # A second build of the same package finishes after the first build's
        # SwiftPM lock is released and before the first copies its outputs.
        writer=second scenario=shared-artifact-competitor swift build --package-path "$source" -c release
    fi
    printf '%s\n' "$release"
else
    file="$source/Sources/DoorayBoardCore/DomainModels.swift"
    if [[ $scenario == drift ]]; then
        sed -i '' '/appVersion[[:space:]]*=/s/"[0-9.]*"/"2.0.0"/' "$file"
    fi
    version=$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$file")
    mkdir -p "$release"
    binary="$release/DoorayBoard"
    printf '#!/bin/bash\n[[ "$1" == --version ]] && printf "DoorayBoard %%s\\\\n" %s\n# %s\n' \
        "$version" "$writer" > "$binary"
    chmod +x "$binary"
    if [[ $scenario == shared-artifact* ]]; then
        icon_generator="$release/DoorayBoardScreenshots"
        printf '#!/bin/bash\n[[ $1 == --generate-icon && $2 == "$sandbox/"* ]] || exit 90\nmkdir -p "$2"\nprintf "%%s\\\\n" %s > "$2/icon"\n' \
            "$writer" > "$icon_generator"
        chmod +x "$icon_generator"
    fi
fi
STUB
cat > bin/iconutil <<'STUB'
#!/bin/bash
set -eu
[[ $# == 5 && $1 == -c && $2 == icns && $3 == "$sandbox/"* && $4 == -o && $5 == "$sandbox/"* ]]
cp "$3/icon" "$5"
STUB
cat > bin/security <<'STUB'
#!/bin/bash
set -eu
if [[ ${setup_read_only:-} == yes ]]; then
    printf 'security %s\n' "$1" >> "$sandbox/setup-calls"
fi
[[ $1 == find-identity && $2 == -v && $3 == -p && $4 == codesigning ]]
if [[ $# == 5 ]]; then
    [[ $5 == "$HOME/Library/Keychains/login.keychain-db" ]]
    case $scenario in
        signer-login|signer-explicit-login)
            printf '  1) %s "DoorayBoard Local Signer"\n     1 valid identities found\n' "$login_hash" ;;
        signer-ambiguous-login)
            printf '  1) %s "DoorayBoard Local Signer"\n  2) %s "DoorayBoard Local Signer"\n     2 valid identities found\n' "$login_hash" "$other_hash" ;;
        signer-custom-login|signer-fingerprint-login)
            printf '  1) %s "Fixture Signer"\n     1 valid identities found\n' "$login_hash" ;;
        signer-unknown-fingerprint) printf '     0 valid identities found\n' ;;
        signer-ambiguous-custom-login)
            printf '  1) %s "Fixture Signer"\n  2) %s "Fixture Signer"\n     2 valid identities found\n' "$login_hash" "$other_hash" ;;
        signer-repeated-login)
            printf '  1) %s "DoorayBoard Local Signer"\n  2) %s "DoorayBoard Local Signer"\n     2 valid identities found\n' "$login_hash" "$(printf '%s' "$login_hash" | tr '[:upper:]' '[:lower:]')" ;;
        signer-no-login|signer-unique-external) printf '     0 valid identities found\n' ;;
        setup-custom-name|setup-hex-name)
            printf '  1) %s "%s"\n     1 valid identities found\n' "$other_hash" "$SIGN_IDENTITY" ;;
        *) exit 90 ;;
    esac
    exit
fi
[[ $# == 4 ]]
case $scenario in
    signer-login|signer-explicit-login|signer-no-login|signer-ambiguous-login)
        name='DoorayBoard Local Signer'; second_hash=$login_hash ;;
    signer-unique-external) name='DoorayBoard Local Signer'; second_hash= ;;
    signer-custom-login|signer-ambiguous-custom-login)
        name='Fixture Signer Extra'; second_hash= ;;
    signer-fingerprint-login)
        name=$SIGN_IDENTITY; second_hash= ;;
    signer-duplicate)
        name='Fixture Signer'; second_hash=$other_hash ;;
    signer-ambiguous|signer-unavailable)
        name='Fixture Signer'; second_hash=$login_hash ;;
    signer-developer-name|signer-developer-fingerprint|signer-unknown-fingerprint)
        # Only the second certificate is a Developer ID identity.
        printf '  1) %s "Fixture Signer"\n  2) %s "Developer ID Application: Fixture"\n     2 valid identities found\n' \
            "$other_hash" "$login_hash"
        exit 0 ;;
    signer-fingerprint)
        # A different certificate with a literal name equal to the requested
        # fingerprint must not win.
        printf '  1) %s "%s"\n  2) %s "Fixture Signer"\n     2 valid identities found\n' \
            "$other_hash" "$SIGN_IDENTITY" "$login_hash"
        exit 0 ;;
    *) exit 90 ;;
esac
printf '  1) %s "%s"\n' "$other_hash" "$name"
[[ $scenario != signer-unavailable ]] || exit 1
if [[ -n $second_hash ]]; then
    printf '  2) %s "%s"\n     2 valid identities found\n' "$second_hash" "$name"
else
    printf '     1 valid identities found\n'
fi
STUB
cat > bin/codesign <<'STUB'
#!/bin/bash
set -eu
app=${!#}
[[ $app == "$sandbox/"* && -f $app/Contents/MacOS/DoorayBoard ]]
if [[ $1 == --verify && $app != */.dooray-board-install.*/DoorayBoard.app ]]; then
    case $scenario:$writer in
        verification:*) exit 1 ;;
        changed-after-publish:*)
            /bin/mv -h "$app" "$APP_PARENT/displaced.app"
            /bin/mv -h "$APP_PARENT/replacement.app" "$app"
            ;;
        rollback-exchange:*) exit 1 ;;
        race:first|mixed-writers:first|lost-ownership:first)
            # Stop just after the first publication; signal only this fixture shell.
            printf 'swapped\n' >&7
            read -r -t 10 action <&8
            [[ $action == interrupt ]]
            [[ $PPID == "${FIXTURE_TARGET_PID:-}" ]] || exit 90
            /bin/kill -TERM "$PPID"
            ;;
    esac
elif [[ $1 == --verify && $scenario:$writer == race:second ]]; then
    printf 'staged\n' >&6
elif [[ $1 == --force && $scenario == staged-* ]]; then
    plist="$app/Contents/Info.plist"
    case $scenario in
        staged-identifier-newline)
            id=$(plutil -extract CFBundleIdentifier raw -o - "$plist")
            plutil -replace CFBundleIdentifier -string "$id"$'\n' "$plist" ;;
        staged-version-newline)
            version=$(plutil -extract CFBundleShortVersionString raw -o - "$plist")
            plutil -replace CFBundleShortVersionString -string "$version"$'\n' "$plist" ;;
        staged-build-version-type)
            plutil -replace CFBundleVersion -integer 1 "$plist" ;;
    esac
elif [[ $1 == --force && $scenario == signer-* ]]; then
    [[ $2 == --deep ]]
    scope=search-list
    if [[ $3 == --keychain ]]; then
        [[ $4 == "$HOME/Library/Keychains/login.keychain-db" ]]
        scope=login
        shift 2
    fi
    protection=ordinary
    if [[ $3 == --options && $4 == runtime && $5 == --timestamp ]]; then
        protection=hardened
        shift 3
    fi
    [[ $# == 5 && $3 == --sign ]]
    printf '%s\n' "$4" > "$sandbox/signer-used"
    printf '%s\n' "$scope" > "$sandbox/signer-scope"
    printf '%s\n' "$protection" > "$sandbox/signer-protection"
fi
STUB
mkdir exchange-bin
cat > exchange-bin/ruby <<'STUB'
#!/bin/bash
set -eu
source=${@: -2:1}
destination=${!#}
[[ $source == "$APP_PARENT/"* && $destination == "$APP_PARENT/"* && $APP_PARENT == "$sandbox/"* ]]
app="$APP_PARENT/DoorayBoard.app"
case $scenario:$source:$destination in
    changed-before-backup:"$app":*/Previous.app|rollback-exchange:"$app":*/.dooray-board-install.*/DoorayBoard.app)
        /bin/mv -h "$app" "$APP_PARENT/displaced.app"
        /bin/mv -h "$APP_PARENT/replacement.app" "$app"
        ;;
    occupied-before-publish:*/.dooray-board-install.*/DoorayBoard.app:"$app")
        /bin/mv -h "$APP_PARENT/replacement.app" "$app"
        ;;
esac
exec /usr/bin/ruby "$@"
STUB
cat > bin/rm <<'STUB'
#!/bin/bash
set -eu
[[ $# == 2 ]]
if [[ $scenario == competing-uninstall && $1 == -f && $2 == "$HOME/Library/LaunchAgents/io.github.ddangjin.dooray-board.plist" ]]; then
    exec /bin/rm "$@"
fi
[[ $1 == -rf ]]
case $2 in
    "$sandbox/"*/.dooray-board-install.*)
        if [[ $scenario == cleanup && -d $2/Previous.app ]]; then
            touch "$sandbox/cleanup-attempted"
            exit 73
        fi
        ;;
    "$sandbox/"*/DoorayBoard.app) ;;
    *) exit 90 ;;
esac
exec /bin/rm "$@"
STUB
mkdir read-only-bin
cat > read-only-bin/mktemp <<'STUB'
#!/bin/bash
printf '%s\n' "${0##*/}" >> "$sandbox/setup-calls"
exit 99
STUB
cp read-only-bin/mktemp read-only-bin/openssl
chmod +x bin/* exchange-bin/* read-only-bin/*
for writer in first second; do
    writer="$writer" scenario=setup swift build --package-path "$sandbox/source-a"
done

fail() {
    printf 'Build lifecycle: %s\n' "$1" >&2
    exit 1
}

prepare_previous() {
    export APP_PARENT="$sandbox/$1"
    app="$APP_PARENT/DoorayBoard.app"
    binary="$app/Contents/MacOS/DoorayBoard"
    mkdir -p "${binary%/*}"
    printf 'previous\n' > "$binary"
    /usr/bin/plutil -create xml1 "$app/Contents/Info.plist"
    /usr/bin/plutil -insert CFBundleIdentifier -string io.github.ddangjin.dooray-board "$app/Contents/Info.plist"
}

cases=(foreign-bundle foreign-bundle-newline linked-bundle linked-contents linked-metadata linked-macos linked-executable
       staged-identifier-newline staged-version-newline staged-build-version-type drift verification cleanup race mixed-writers lost-ownership competing-uninstall absolute cdpath newline source-and-release-newline
       shared-artifact shared-artifact-environment registration-interrupt registration-interrupt-fresh registration-failure
       changed-before-backup occupied-before-publish changed-after-publish rollback-exchange
       signer-login signer-explicit-login signer-ambiguous-login signer-repeated-login signer-no-login signer-unique-external signer-ambiguous signer-unavailable signer-duplicate signer-fingerprint
       signer-custom-login signer-ambiguous-custom-login signer-fingerprint-login
       signer-developer-name signer-developer-fingerprint signer-unknown-fingerprint signer-ad-hoc
       setup-ambiguous-login setup-unique-login setup-repeated-fingerprint setup-custom-name setup-hex-name)
failed=0
passed=0
for case_name in "${cases[@]}"; do
    if [[ $# != 0 && $case_name != "$1" ]]; then continue; fi
    if (
        export scenario=$case_name writer=second
        status=0
        case $case_name in
            setup-*)
                export login_hash=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA other_hash=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
                identity=
                case $case_name in
                    setup-ambiguous-login) scenario=signer-ambiguous-login ;;
                    setup-unique-login) scenario=signer-login ;;
                    setup-repeated-fingerprint) scenario=signer-repeated-login ;;
                    setup-custom-name) identity="${login_hash%?}G" ;;
                    setup-hex-name) identity="${login_hash%?}f" ;;
                esac
                mkdir -p "$HOME/Library/Keychains"
                : > setup-calls
                PATH="$sandbox/read-only-bin:$PATH" setup_read_only=yes SIGN_IDENTITY="$identity" \
                    /bin/bash source-a/setup-signing-cert.sh > setup.log 2>&1 || status=$?
                if [[ $case_name != setup-hex-name ]]; then
                    [[ $(<setup-calls) == 'security find-identity' ]] ||
                        fail "$case_name must only query signing identities"
                fi
                case $case_name in
                    setup-ambiguous-login)
                        [[ $status == 1 ]] ||
                            fail "$case_name must reject two distinct fingerprints for the same name (exit=$status)"
                        grep -Fiq 'ambiguous' setup.log || fail "$case_name did not report the ambiguity"
                        ! grep -Fq 'already exists' setup.log || fail "$case_name reported success"
                        ;;
                    setup-hex-name)
                        [[ $status == 1 && ! -s setup-calls ]] &&
                            grep -Fiq '40 hexadecimal characters' setup.log ||
                            fail "$case_name must reject a fingerprint-shaped name before calling signing tools (exit=$status, calls=$(<setup-calls))"
                        ;;
                    *)
                        [[ $status == 0 ]] && grep -Fq 'already exists' setup.log ||
                            fail "$case_name must accept the existing unique identity (exit=$status)"
                        ;;
                esac ;;
            signer-*)
                prepare_previous "$case_name"
                export login_hash=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA other_hash=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB
                identity='Fixture Signer'
                case $case_name in
                    signer-login|signer-ambiguous-login|signer-repeated-login|signer-no-login|signer-unique-external) identity= ;;
                    signer-explicit-login) identity='DoorayBoard Local Signer' ;;
                    signer-fingerprint|signer-fingerprint-login|signer-developer-fingerprint)
                        identity=$(printf '%s' "$login_hash" | tr '[:upper:]' '[:lower:]') ;;
                    signer-developer-name) identity='Developer ID Application: Fixture' ;;
                    signer-unknown-fingerprint) identity=CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC ;;
                    signer-ad-hoc) identity=- ;;
                esac
                /bin/rm -f "$sandbox/signer-used" "$sandbox/signer-scope" "$sandbox/signer-protection"
                SIGN_IDENTITY="$identity" /bin/bash source-a/build.sh > build.log 2>&1 || status=$?
                observed=none
                if [[ -f signer-used ]]; then observed=$(<signer-used); fi
                case $case_name in
                    signer-ambiguous*|signer-no-login|signer-unavailable|signer-unknown-fingerprint)
                        [[ $status == 1 && $observed == none && $(<"$binary") == previous ]] ||
                            fail "$case_name must reject unresolved signing without replacing the app (exit=$status, signer=$observed)"
                        case $case_name in
                            signer-unavailable) grep -Fiq 'could not list' build.log || fail "$case_name did not report the lookup failure" ;;
                            signer-unknown-fingerprint) grep -Fiq 'not found' build.log || fail "$case_name did not report the missing identity" ;;
                            *) grep -Fiq 'ambiguous' build.log || fail "$case_name did not report the ambiguity" ;;
                        esac ;;
                    *)
                        expected=$login_hash
                        case $case_name in
                            signer-duplicate|signer-unique-external) expected=$other_hash ;;
                            signer-ad-hoc) expected=- ;;
                        esac
                        [[ $status == 0 && $observed == "$expected" ]] &&
                            cmp -s "$binary" second/DoorayBoard ||
                            fail "$case_name must install with $expected (exit=$status, signer=$observed)"
                        expected_scope=search-list
                        case $case_name in
                            signer-login|signer-explicit-login|signer-repeated-login|signer-custom-login|signer-fingerprint-login)
                                expected_scope=login ;;
                        esac
                        [[ $(<signer-scope) == "$expected_scope" ]] ||
                            fail "$case_name must sign using $expected_scope (scope=$(<signer-scope))"
                        expected_protection=ordinary
                        if [[ $case_name == signer-developer-* ]]; then expected_protection=hardened; fi
                        [[ $(<signer-protection) == "$expected_protection" ]] ||
                            fail "$case_name must sign with $expected_protection protection (observed=$(<signer-protection))"
                        ;;
                esac ;;
            foreign-bundle*|staged-*)
                prepare_previous "$case_name"
                plist="$app/Contents/Info.plist"
                diagnostic='Refusing to replace'
                source_script=source-a/build.sh
                case $case_name in
                    foreign-bundle) plutil -replace CFBundleIdentifier -string other "$plist" ;;
                    foreign-bundle-newline)
                        plutil -replace CFBundleIdentifier -string $'io.github.ddangjin.dooray-board\n' "$plist" ;;
                    staged-build-version-type)
                        # The raw bytes of the integer and string must be identical.
                        cp -R source-a source-numeric-version
                        sed -i '' '/appVersion[[:space:]]*=/s/"[0-9.]*"/"1"/' \
                            source-numeric-version/Sources/DoorayBoardCore/DomainModels.swift
                        source_script=source-numeric-version/build.sh
                        diagnostic='staged bundle' ;;
                    staged-*) diagnostic='staged bundle' ;;
                esac
                cp "$plist" original-info.plist
                /bin/bash "$source_script" > build.log 2>&1 || status=$?
                [[ $status == 1 && $(<"$binary") == previous ]] &&
                    cmp -s "$plist" original-info.plist && grep -Fq "$diagnostic" build.log ||
                    fail "$case_name must refuse publication and preserve the previous app (exit=$status)"
                ;;
            linked-*)
                prepare_previous "$case_name"
                printf 'unrelated data\n' > "$app/keep"
                case $case_name in
                    linked-bundle) link="$app" ;;
                    linked-contents) link="$app/Contents" ;;
                    linked-metadata) link="$app/Contents/Info.plist" ;;
                    linked-macos) link="$app/Contents/MacOS" ;;
                    linked-executable) link="$binary" ;;
                esac
                target="$APP_PARENT/link-target"
                mv "$link" "$target"
                ln -s "$target" "$link"
                cp -R "$target" "$APP_PARENT/link-original"
                /bin/bash source-a/build.sh > build.log 2>&1 || status=$?
                preserved=no
                if [[ -L $link && $(readlink "$link") == "$target" &&
                      -f $app/keep && $(<"$app/keep") == 'unrelated data' ]]; then
                    preserved=yes
                fi
                diff -r "$target" "$APP_PARENT/link-original" || fail "$case_name changed the link target"
                [[ $status == 1 && $preserved == yes ]] ||
                    fail "$case_name must preserve the unrelated bundle (exit $status, preserved=$preserved)"
                grep -Fq 'Refusing to replace' build.log || fail "$case_name did not reach the existing bundle check"
                ;;
            drift)
                prepare_previous "$case_name"
                cp -R source-a source-drift
                mkdir drift-release
                export fixture_release="$sandbox/drift-release"
                /bin/bash source-drift/build.sh > build.log 2>&1 || status=$?
                if [[ $status == 0 ]]; then
                    label=$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")
                    compiled=$("$binary" --version)
                    [[ $compiled == "DoorayBoard $label" ]] || fail "executable $compiled labelled $label"
                else
                    [[ $status == 1 && $(<"$binary") == previous ]] &&
                        grep -Fq 'does not match the source version' build.log ||
                        fail 'expected version mismatch to leave the prior app installed'
                fi ;;
            verification)
                prepare_previous "$case_name"
                /bin/bash source-a/build.sh > build.log 2>&1 || status=$?
                [[ $status == 1 && $(<"$binary") == previous ]] || fail 'failed verification did not restore the previous app'
                ;;
            shared-artifact*)
                prepare_previous "$case_name"
                export writer=first fixture_release="$sandbox/shared-output"
                if [[ $case_name == shared-artifact-environment ]]; then
                    export SWIFTPM_BUILD_DIR="$fixture_release"
                fi
                /bin/bash source-a/build.sh > build.log 2>&1 || status=$?
                cmp -s "$fixture_release/DoorayBoard" second/DoorayBoard &&
                    "$fixture_release/DoorayBoardScreenshots" --generate-icon "$sandbox/shared-icon" &&
                    [[ $(<"$sandbox/shared-icon/icon") == second ]] ||
                    fail 'competing build did not replace both shared products'
                [[ $status == 0 ]] && cmp -s "$binary" first/DoorayBoard &&
                    [[ $(<"$app/Contents/Resources/AppIcon.icns") == first ]] ||
                    fail "build did not install its own same-version executable and icon (exit=$status)"
                ;;
            registration-*)
                prepare_previous "$case_name"
                if [[ $case_name == registration-interrupt-fresh ]]; then /bin/rm -rf "$app"; fi
                # Redirect both the directory guard and the command in the
                # fixture copy. Execute the installed TERM handler in this
                # shell, at the registration boundary, without sending a signal.
                sed -e 's|^LSREGISTER=.*|LSREGISTER="$sandbox/bin/swift"|' \
                    -e 's|"\$APP_PARENT" == /Applications|"$APP_PARENT" == "$sandbox/$scenario"|' \
                    -e 's|"\$LSREGISTER" -f |fixture_register -f |' \
                    source-a/build.sh > source-a/build-registration.sh
                cat > registration-env <<'STUB'
fixture_register() {
    [[ $# == 2 && $1 == -f && $2 == "$APP_PARENT/DoorayBoard.app" && $APP_PARENT == "$sandbox/"* ]] || exit 90
    cmp -s "$2/Contents/MacOS/DoorayBoard" "$sandbox/second/DoorayBoard" || exit 90
    touch "$sandbox/attempted-$scenario"
    if [[ $scenario == registration-failure ]]; then return 73; fi
    run_trap() { eval "$3"; }
    eval "run_trap $(trap -p TERM)"
    exit 90
}
STUB
                (
                    BASH_ENV="$sandbox/registration-env" /bin/bash source-a/build-registration.sh &&
                        touch "$sandbox/restarted-$scenario"
                ) > build.log 2>&1 || status=$?
                [[ -f attempted-$scenario ]] || fail 'fixture did not reach registration with the verified app'
                if [[ $case_name == registration-failure ]]; then
                    [[ $status == 0 && -f restarted-$scenario ]] && cmp -s "$binary" second/DoorayBoard &&
                        grep -Fq 'Built and signed:' build.log ||
                        fail "optional registration failure blocked restart (exit=$status)"
                else
                    [[ $status == 143 && ! -e restarted-$scenario ]] && ! grep -Fq 'Built and signed:' build.log ||
                        fail "registration interrupt did not report interruption (exit=$status)"
                    if [[ $case_name == registration-interrupt-fresh ]]; then
                        [[ ! -e $app ]] || fail 'registration interrupt left a new app installed'
                    else
                        [[ $(<"$binary") == previous ]] || fail 'registration interrupt did not restore the previous app'
                    fi
                fi
                ;;
            changed-before-backup|occupied-before-publish|changed-after-publish|rollback-exchange)
                prepare_previous "$case_name"
                cp -R "$app" "$APP_PARENT/replacement.app"
                plutil -replace CFBundleIdentifier -string unrelated "$APP_PARENT/replacement.app/Contents/Info.plist"
                printf 'foreign\n' > "$APP_PARENT/replacement.app/Contents/MacOS/DoorayBoard"
                cp -R "$APP_PARENT/replacement.app" "$APP_PARENT/expected.app"
                PATH="$sandbox/exchange-bin:$PATH" /bin/bash source-a/build.sh > build.log 2>&1 || status=$?
                if [[ $status != 1 ]] || ! diff -r "$APP_PARENT/expected.app" "$app" ||
                    grep -Fq 'Built and signed:' build.log; then
                    cat build.log >&2
                    fail "$case_name must refuse without losing or overwriting the other bundle (exit=$status)"
                fi
                if [[ $case_name == changed-before-backup ]]; then
                    previous="$APP_PARENT/displaced.app"
                else
                    backups=("$APP_PARENT"/.dooray-board-install.*/Previous.app)
                    previous=${backups[0]}
                    grep -Fq "${previous%/*}" build.log || fail 'recovery workspace location was not reported'
                fi
                [[ -f $previous/Contents/MacOS/DoorayBoard &&
                    $(<"$previous/Contents/MacOS/DoorayBoard") == previous ]] || fail 'original bundle was not preserved'
                ;;
            cleanup)
                prepare_previous "$case_name"
                ( /bin/bash source-a/build.sh && touch "$sandbox/restarted" ) > build.log 2>&1 || status=$?
                [[ -f cleanup-attempted ]] && cmp -s "$binary" second/DoorayBoard || fail 'fixture did not reach post-install backup cleanup'
                [[ $status == 0 && -f restarted ]] || fail "post-commit cleanup blocked restart (exit $status)"
                grep -Fq 'Warning:' build.log || fail 'a retained backup was not reported'
                backups=("$APP_PARENT"/.dooray-board-install.*/Previous.app)
                [[ ${#backups[@]} == 1 && $(<"${backups[0]}/Contents/MacOS/DoorayBoard") == previous ]] ||
                    fail 'a failed cleanup did not leave the previous app at the reported path'
                ;;
            race)
                prepare_previous "$case_name"
                ln -s "$APP_PARENT" "$sandbox/race-alias"
                mkfifo first-ready first-release second-ready second-result || fail 'cannot create race pipes'
                exec 7<>first-ready 8<>first-release 6<>second-ready 5<>second-result
                writer=first /bin/bash -c 'export FIXTURE_TARGET_PID=$$; exec /bin/bash source-a/build.sh' > first.log 2>&1 &
                first=$!
                if ! read -r -t 5 ready <&7 || [[ $ready != swapped ]] || ! cmp -s "$binary" first/DoorayBoard; then
                    printf 'interrupt\n' >&8
                    wait "$first" || true
                    fail 'fixture did not pause the first published app'
                fi
                (
                    APP_PARENT="$sandbox/race-alias" /bin/bash source-b/build.sh > second.log 2>&1 || status=$?
                    printf '%s\n' "$status" >&5
                ) &
                second=$!
                staged=
                read -r -t 5 staged <&6 || true
                second_status=
                read -r -t 1 second_status <&5 || true
                cp "$binary" during
                printf 'interrupt\n' >&8
                wait "$first" || status=$?
                wait "$second"
                if [[ -z $second_status ]]; then read -r -t 1 second_status <&5; fi
                if [[ $staged != staged || $status != 143 || $second_status != 0 ]] ||
                    ! cmp -s during first/DoorayBoard || ! cmp -s "$binary" second/DoorayBoard; then
                    printf 'Build race: staged=%s first exit=%s second exit=%s\n' \
                        "$staged" "$status" "$second_status" >&2
                    exit 1
                fi
                ;;
            mixed-writers|lost-ownership)
                prepare_previous "$case_name"
                if [[ $case_name == mixed-writers ]]; then
                    /usr/bin/xcrun swiftc -warnings-as-errors -swift-version 6 -o "$sandbox/updater" \
                        "$ROOT/Sources/DoorayBoardAdapters/UpdateBundleSwap.swift" "$ROOT/Tests/Fixtures/UpdateBundleSwapFixture.swift" || exit 1
                fi
                mkfifo "$case_name-ready" "$case_name-release" "$case_name-result" || fail 'cannot create update pipes'
                exec 7<>"$case_name-ready" 8<>"$case_name-release" 5<>"$case_name-result"
                writer=first /bin/bash -c 'export FIXTURE_TARGET_PID=$$; exec /bin/bash source-a/build.sh' > first.log 2>&1 &
                first=$!
                if ! read -r -t 5 ready <&7 || [[ $ready != swapped ]] || ! cmp -s "$binary" first/DoorayBoard; then
                    printf 'interrupt\n' >&8
                    wait "$first" || true
                    fail 'fixture did not pause the published build before verification'
                fi
                mkdir -p "$APP_PARENT/staged.app/Contents/MacOS"
                printf 'update\n' > "$APP_PARENT/staged.app/Contents/MacOS/DoorayBoard"
                if [[ $case_name == mixed-writers ]]; then
                    (
                        swap_status=0
                        "$sandbox/updater" "$APP_PARENT" publish >&5 || swap_status=$?
                        printf '%s\n' "$swap_status" >&5
                    ) &
                    updater=$!
                    if ! read -r -t 5 ready <&5 || [[ $ready != captured ]]; then
                        printf 'interrupt\n' >&8
                        wait "$first" || true
                        wait "$updater"
                        fail 'updater did not capture the bundle before build rollback'
                    fi
                    completed_while_locked=false
                    if read -r -t 1 swap_status <&5; then completed_while_locked=true; fi
                    cp "$binary" during
                else
                    # A writer outside the locking protocol put a different bundle in place.
                    mv -h "$app" "$APP_PARENT/displaced.app"
                    mv -h "$APP_PARENT/staged.app" "$app"
                fi
                printf 'interrupt\n' >&8
                wait "$first" || status=$?
                if [[ $case_name == mixed-writers ]]; then
                    wait "$updater"
                    if ! $completed_while_locked; then read -r -t 1 swap_status <&5; fi
                    # The updater captured the now-rolled-back build, not the restored app.
                    if $completed_while_locked || ! cmp -s during first/DoorayBoard ||
                        [[ $status != 143 || $swap_status != 76 || $(<"$binary") != previous ||
                           $(<"$APP_PARENT/staged.app/Contents/MacOS/DoorayBoard") != update ]]; then
                        fail "build lock: updater completed early=$completed_while_locked, exit=$status/$swap_status, final=$(<"$binary")"
                    fi
                else
                    [[ $status != 0 && $(<"$binary") == update ]] || fail "rollback clobbered a different bundle (exit $status)"
                    backups=("$APP_PARENT"/.dooray-board-install.*/Previous.app)
                    [[ ${#backups[@]} == 1 && $(<"${backups[0]}/Contents/MacOS/DoorayBoard") == previous ]] ||
                        fail 'rollback did not preserve the original bundle for recovery'
                fi
                ;;
            competing-uninstall)
                prepare_previous "$case_name"
                trap '/bin/rm -f "$sandbox/bin/ruby" "$sandbox/bin/launchctl" "$sandbox/bin/pgrep"' EXIT
                cp "$ROOT/uninstall.sh" source-b/
                sed 's|^APP_DIR=/Applications/DoorayBoard.app$|APP_DIR="$APP_PARENT/DoorayBoard.app"|' \
                    "$ROOT/launchagent-common.sh" > source-b/launchagent-common.sh
                grep -Fxq 'APP_DIR="$APP_PARENT/DoorayBoard.app"' source-b/launchagent-common.sh ||
                    fail 'could not redirect uninstall to the fixture app'
                mkdir -p "$HOME/Library/LaunchAgents"
                export label=io.github.ddangjin.dooray-board
                export plist="$HOME/Library/LaunchAgents/$label.plist"
                /usr/bin/plutil -create xml1 "$plist"
                /usr/bin/plutil -insert Label -string "$label" "$plist"
                /usr/bin/plutil -insert Program -string "$binary" "$plist"
                touch registered
                cat > bin/ruby <<'STUB'
#!/bin/bash
set -eu
source=${@: -2:1}
destination=${!#}
[[ $source == "$APP_PARENT/"* || $source == "$HOME/Library/LaunchAgents/"* ]]
[[ $destination == "$APP_PARENT/"* || $destination == "$HOME/Library/LaunchAgents/"* ]]
if [[ $source == "$APP_PARENT"/.dooray-board-install.*/DoorayBoard.app && $destination == "$APP_PARENT/DoorayBoard.app" ]]; then
    backup="${source%/*}/Previous.app/Contents/MacOS/DoorayBoard"
    [[ $(<"$backup") == previous && ! -e $destination ]]
    printf 'backed-up\n' >&7
    read -r -t 12 action <&8
    [[ $action == publish ]]
fi
exec /usr/bin/ruby "$@"
STUB
                cat > bin/launchctl <<'STUB'
#!/bin/bash
set -eu
touch "$sandbox/uninstall-contacted-launchctl"
case "$1:$2" in
    "print:gui/$(id -u)/$label")
        [[ -f "$sandbox/registered" ]] || exit 113
        printf '%s = {\n\tpath = %s\n\tprogram = %s\n}\n' \
            "$2" "$plist" "$APP_PARENT/DoorayBoard.app/Contents/MacOS/DoorayBoard"
        ;;
    "print:gui/$(id -u)") ;;
    "bootout:gui/$(id -u)/$label") /bin/rm -f "$sandbox/registered" ;;
    *) exit 90 ;;
esac
STUB
                printf '#!/bin/bash\nexit 1\n' > bin/pgrep
                kill() { touch "$sandbox/unexpected-signal"; return 90; }
                export -f kill
                chmod +x bin/ruby bin/launchctl bin/pgrep
                mkfifo uninstall-build-ready uninstall-build-release || fail 'cannot create competing uninstall pipes'
                exec 7<>uninstall-build-ready 8<>uninstall-build-release
                /bin/bash source-a/build.sh > build.log 2>&1 &
                builder=$!
                lock_status=0
                if read -r -t 5 ready <&7 && [[ $ready == backed-up ]]; then
                    /usr/bin/perl -MFcntl=:flock -e '
                        open my $directory, "<", $ARGV[0] or die $!;
                        exit(flock($directory, LOCK_EX | LOCK_NB) ? 0 : ($!{EWOULDBLOCK} ? 75 : 1));
                    ' "$APP_PARENT" || lock_status=$?
                fi
                if [[ $lock_status != 75 ]]; then
                    printf 'publish\n' >&8
                    wait "$builder" || :
                    cat build.log >&2
                    fail 'fixture did not reach publication with the destination lock held'
                fi
                uninstall_status=0
                /bin/bash source-b/uninstall.sh > uninstall.log 2>&1 || uninstall_status=$?
                during=present
                if [[ ! -f $plist || ! -e registered ]]; then during=removed; fi
                printf 'publish\n' >&8
                wait "$builder" || status=$?
                [[ ! -e unexpected-signal && $status == 0 ]] && cmp -s "$binary" second/DoorayBoard ||
                    fail "build exit=$status or signal attempted"
                if [[ $uninstall_status != 1 || $during != present || -e uninstall-contacted-launchctl ]] ||
                   ! grep -Fq 'Cannot lock the installation directory' uninstall.log; then
                    cat uninstall.log >&2
                    fail "uninstall must reject before touching registration while a build publishes; exit=$uninstall_status, service/plist=$during"
                fi
                /bin/bash source-b/uninstall.sh > uninstall.log 2>&1 ||
                    { cat uninstall.log >&2; fail 'uninstall could not retry after publication'; }
                [[ ! -e $app && ! -e $plist && ! -e registered && ! -e unexpected-signal ]] ||
                    fail 'uninstall retry did not remove the published app and its registration'
                ;;
            *)
                name='build output'
                mkdir -p "caller/$name" "search/$name" 'caller/newline output'
                cd caller
                source_script="$sandbox/source-a/build.sh"
                export CDPATH="$sandbox/search"
                case $case_name in
                    absolute) input="$PWD/absolute $name"; expected=$input; wrong="$sandbox/search/$name" ;;
                    cdpath) input=$name; expected="$PWD/$name"; wrong="$sandbox/search/$name" ;;
                    newline) wrong="$PWD/newline output"; expected="$wrong"$'\n'; input=$expected ;;
                    source-and-release-newline)
                        source_script="$source_with_newline/build.sh"
                        export fixture_release="$sandbox/release with space"$'\n' fixture_bin_suffix=$'\n'
                        mkdir "$fixture_release"
                        cp ../second/DoorayBoard "$fixture_release/"
                        input="$PWD/source and release"; expected=$input; wrong="$sandbox/search/$name"
                        ;;
                esac
                APP_PARENT="$input" /bin/bash "$source_script" > ../build.log 2>&1 || status=$?
                if [[ $status != 0 || -e $wrong/DoorayBoard.app ]] ||
                    ! cmp -s "$expected/DoorayBoard.app/Contents/MacOS/DoorayBoard" ../second/DoorayBoard; then
                    printf 'Build %s: exit=%s; expected app under %q, not %q.\n' "$case_name" "$status" "$expected" "$wrong" >&2
                    cat ../build.log >&2
                    exit 1
                fi
                ;;
        esac
    ); then
        passed=$((passed + 1))
    else
        failed=$((failed + 1))
    fi
done
printf 'Build lifecycle: %d passed, %d failed.\n' "$passed" "$failed"
[[ $failed == 0 && $passed != 0 ]]
