#!/bin/bash
set -euo pipefail
ROOT=$(cd -- "${BASH_SOURCE[0]%/*}/.." && pwd -P)
sandbox=$(mktemp -d)
sandbox=$(cd -- "$sandbox" && pwd -P)
trap '/bin/rm -rf "$sandbox"' EXIT
export SIGNING_FIXTURE="$sandbox" SIGN_IDENTITY='Fixture Concurrent Signer'
mkdir -p "$sandbox"/{bin,copy-a,copy-b}
for copy in copy-a copy-b; do
    sed 's|/usr/bin/openssl|${SIGNING_FIXTURE}/bin/openssl|g' "$ROOT/setup-signing-cert.sh" > "$sandbox/$copy/setup.sh"
    grep -Fq 'OPENSSL_BIN="${SIGNING_FIXTURE}/bin/openssl"' "$sandbox/$copy/setup.sh"
done
cat > "$sandbox/bin/mktemp" <<'SH'
#!/bin/bash
set -eu
[[ $# == 1 && $1 == -d && $TMPDIR == "$SIGNING_FIXTURE/"* ]]
exec /usr/bin/mktemp -d "$TMPDIR/setup.XXXXXX"
SH
cat > "$sandbox/bin/openssl" <<'SH'
#!/bin/bash
set -eu
case "$1" in
    rand) echo fixture ;;
    version) echo 'Fixture SSL' ;;
    req|pkcs12)
        mode=$1
        while [[ $# -gt 1 && $1 != -out ]]; do shift; done
        [[ $1 == -out && $2 == "$TMPDIR/"* ]]
        if [[ $mode == req ]]; then
            touch "$TMPDIR/generated"
            printf '%s\n' '-----BEGIN CERTIFICATE-----' "$caller" '-----END CERTIFICATE-----' > "$2"
        else
            printf '%s\n' "$caller" > "$2"
        fi ;;
    x509)
        [[ ${!#} == "$TMPDIR/"* ]]
        case "$2" in
            -noout)
                [[ $(sed -n '2p' "${!#}") == first ]]
                echo 'SHA1 Fingerprint=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA' ;;
            -subject)
                entry=$(sed -n '2p' "${!#}")
                case "$entry" in
                    archive) printf 'subject=O=Fixture\\,CN=%s,CN=%s Archive\n' "$SIGN_IDENTITY" "$SIGN_IDENTITY" ;;
                    keyless) printf 'subject=O=Fixture+CN=%s,C=US\n' "$SIGN_IDENTITY" ;;
                    unreadable) exit 1 ;;
                    *) exit 90 ;;
                esac ;;
            -checkend) ;;
            *) exit 90 ;;
        esac ;;
    *) exit 90 ;;
esac
SH
cat > "$sandbox/bin/security" <<'SH'
#!/bin/bash
set -eu
keychain="$HOME/Library/Keychains/login.keychain-db"
gate() {
    if [[ $caller == first && $1 == "$pause_at" ]]; then
        printf 'ready\n' >&7
        read -r -t 15 resume <&8
        [[ $resume == resume ]]
    fi
}
case "$*" in
    "find-identity -v -p codesigning $keychain"|"find-identity -p codesigning $keychain")
        if [[ $2 == -v ]]; then
            if [[ $scenario == identity-lookup-error && ! -e "$TMPDIR/lookup-failed" ]]; then
                touch "$TMPDIR/lookup-failed"
                exit 12
            fi
            state=trusted
            if [[ -f "$TMPDIR/trusted-first" ]]; then
                gate verify
                if [[ $scenario == verify ]]; then printf '%s verify\n' "$caller" >> "$TMPDIR/events"; fi
            else
                gate lookup
            fi
        else
            state=imported
        fi
        for entry in first second; do
            [[ -f "$TMPDIR/$state-$entry" ]] || continue
            case "$entry" in
                first) printf '  1) AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "%s"\n' "$SIGN_IDENTITY" ;;
                second) printf '  2) BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB "%s"\n' "$SIGN_IDENTITY" ;;
            esac
        done ;;
    "find-certificate -a -c $SIGN_IDENTITY -p $keychain")
        case "$scenario" in
            certificate-lookup-error) exit 12 ;;
            certificate-not-found) exit 44 ;;
        esac
        for entry in archive keyless unreadable first second; do
            [[ -f "$TMPDIR/imported-$entry" ]] || continue
            printf '%s\n' '-----BEGIN CERTIFICATE-----' "$entry" '-----END CERTIFICATE-----'
        done ;;
    "import $TMPDIR/"*" -k $keychain -P fixture -T /usr/bin/codesign -T /usr/bin/security")
        [[ $(<"$2") == "$caller" ]]
        gate import
        printf '%s import\n' "$caller" >> "$TMPDIR/events"
        touch "$TMPDIR/imported-$caller" ;;
    "add-trusted-cert -p codeSign -k $keychain $TMPDIR/"*)
        entry=$(sed -n '2p' "${!#}")
        [[ $entry == first || $entry == second ]]
        [[ -f "$TMPDIR/imported-$entry" ]]
        gate trust
        printf '%s trust %s\n' "$caller" "$entry" >> "$TMPDIR/events"
        if [[ $scenario == retry && $caller == first ]]; then exit 1; fi
        touch "$TMPDIR/trusted-$entry"
        case "$scenario" in
            verify-ambiguous|recover-ambiguous) touch "$TMPDIR/trusted-second" ;;
        esac ;;
    *) printf 'Unexpected synthetic security argument: <%s>\n' "$@" >&2; exit 90 ;;
esac
SH
chmod +x "$sandbox/bin/"{mktemp,openssl,security}
export PATH="$sandbox/bin:/usr/bin:/bin"

failed=0
for scenario in identity-lookup-error certificate-lookup-error certificate-not-found similar-certificate exact-keyless unreadable-certificate verify-ambiguous recover-ambiguous; do
    if ! (
        export scenario caller=first pause_at=never HOME="$sandbox/$scenario/home" TMPDIR="$sandbox/$scenario"
        mkdir -p "$HOME/Library/Keychains" || exit
        case "$scenario" in
            identity-lookup-error)
                caller=second
                touch "$TMPDIR/"{imported-first,trusted-first} || exit
                diagnostic='Could not list signing identities' ;;
            certificate-lookup-error)
                caller=second
                touch "$TMPDIR/imported-first" || exit
                diagnostic='Could not look up certificate' ;;
            similar-certificate)
                touch "$TMPDIR/imported-archive" || exit ;;
            exact-keyless)
                touch "$TMPDIR/"{imported-archive,imported-keyless} || exit
                diagnostic='without a matching private key' ;;
            unreadable-certificate)
                touch "$TMPDIR/imported-unreadable" || exit
                diagnostic='Could not inspect' ;;
            verify-ambiguous|recover-ambiguous)
                if [[ $scenario == recover-ambiguous ]]; then touch "$TMPDIR/imported-first" || exit; fi
                diagnostic='ambiguous' ;;
        esac
        status=0
        /bin/bash "$sandbox/copy-a/setup.sh" > "$TMPDIR/setup.log" 2>&1 || status=$?
        case "$scenario" in
            *-lookup-error|exact-keyless|unreadable-certificate)
                [[ $status != 0 && ! -e "$TMPDIR/generated" && ! -e "$TMPDIR/events" ]] &&
                    grep -Fq "$diagnostic" "$TMPDIR/setup.log" && ! grep -q '^Done\.' "$TMPDIR/setup.log" ;;
            certificate-not-found)
                [[ $status == 0 && -f "$TMPDIR/trusted-first" ]] && grep -q '^Done\.' "$TMPDIR/setup.log" ;;
            similar-certificate)
                [[ $status == 0 && -f "$TMPDIR/trusted-first" && -f "$TMPDIR/imported-archive" &&
                   $(<"$TMPDIR/events") == $'first import\nfirst trust first' ]] &&
                    grep -q '^Done\.' "$TMPDIR/setup.log" ;;
            *-ambiguous)
                [[ $status != 0 ]] && grep -Fq "$diagnostic" "$TMPDIR/setup.log" &&
                    ! grep -Eq '^Done\.|^[[:space:]]*[12]\)' "$TMPDIR/setup.log" ;;
        esac || {
            printf 'Signing setup (%s): unexpected result (exit %s).\n' "$scenario" "$status" >&2
            cat "$TMPDIR/setup.log" >&2
            exit 1
        }
        printf 'Signing setup (%s): passed.\n' "$scenario"
    ); then
        failed=1
    fi
done

for scenario in lookup create recover retry verify; do
    if ! (
        export scenario HOME="$sandbox/$scenario/home" TMPDIR="$sandbox/$scenario"
        keychain_dir="$HOME/Library/Keychains"
        mkdir -p "$keychain_dir" || exit
        if [[ $scenario == recover ]]; then touch "$TMPDIR/imported-first" || exit; fi
        export pause_at
        case "$scenario" in
            create) pause_at=import ;;
            recover|retry) pause_at=trust ;;
            *) pause_at=$scenario ;;
        esac
        mkfifo "$TMPDIR/ready" "$TMPDIR/resume" "$TMPDIR/started" || exit
        exec 7<>"$TMPDIR/ready" 8<>"$TMPDIR/resume" 6<>"$TMPDIR/started"
        (
            status=0
            caller=first /bin/bash "$sandbox/copy-a/setup.sh" || status=$?
            printf 'finished\n' >&7
            exit "$status"
        ) > "$TMPDIR/first.log" 2>&1 &
        first=$!
        if ! read -r -t 10 ready <&7 || [[ $ready != ready ]]; then
            wait "$first" || :
            cat "$TMPDIR/first.log" >&2
            exit 1
        fi
        lock_status=0
        /usr/bin/perl -MFcntl=:flock -e '
            open my $directory, "<", $ARGV[0] or die $!;
            exit(flock($directory, LOCK_EX | LOCK_NB) ? 0 : ($!{EWOULDBLOCK} ? 75 : 1));
        ' "$keychain_dir" || lock_status=$?
        (
            printf 'started\n' >&6
            caller=second exec /bin/bash "$sandbox/copy-b/setup.sh"
        ) > "$TMPDIR/second.log" 2>&1 &
        second=$!
        started=
        read -r -t 10 started <&6 || :
        first_status=0 second_status=0
        # With no lock, finish the overlapping second invocation before allowing the first to proceed.
        if [[ $lock_status == 0 ]]; then wait "$second" || second_status=$?; fi
        printf 'resume\n' >&8
        wait "$first" || first_status=$?
        if [[ $lock_status != 0 ]]; then wait "$second" || second_status=$?; fi
        case "$scenario" in
            lookup|create) expected=$'first import\nfirst trust first'; expected_first=0 ;;
            recover) expected='first trust first'; expected_first=0 ;;
            retry) expected=$'first import\nfirst trust first\nsecond trust first'; expected_first=1 ;;
            verify) expected=$'first import\nfirst trust first\nfirst verify\nsecond verify'; expected_first=0 ;;
        esac
        observed=$(<"$TMPDIR/events")
        if [[ ( $lock_status != 0 && $lock_status != 75 ) || $started != started ||
              $first_status != "$expected_first" || $second_status != 0 ||
              $observed != "$expected" || ! -f "$TMPDIR/trusted-first" || -e "$TMPDIR/trusted-second" ]]; then
            printf 'Overlapping signing setup (%s): expected one trusted identity and ordered changes (exits %s/0); observed exits %s/%s and changes:\n%s\n' \
                "$scenario" "$expected_first" "$first_status" "$second_status" "$observed" >&2
            cat "$TMPDIR/first.log" "$TMPDIR/second.log" >&2
            exit 1
        fi
        case "$scenario" in
            retry) grep -Fq 'Found existing untrusted certificate' "$TMPDIR/second.log" || exit ;;
            *) grep -Fq 'already exists' "$TMPDIR/second.log" || exit ;;
        esac
        printf 'Overlapping signing setup (%s): preserved a unique trusted identity.\n' "$scenario"
    ); then
        failed=1
    fi
done
exit "$failed"
