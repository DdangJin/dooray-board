#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run setup-signing-cert.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

CERT_NAME="${SIGN_IDENTITY:-DoorayBoard Local Signer}"

# The name is written unquoted to openssl.cnf. Only accept text OpenSSL
# will read literally, without comment stripping, expansion, or trimming.
valid_signer_name() {
    local LC_ALL=C
    [[ "$1" =~ ^[A-Za-z0-9]([A-Za-z0-9._\ -]*[A-Za-z0-9._-])?$ ]]
}
if ! valid_signer_name "$CERT_NAME"; then
    echo "Error: Invalid SIGN_IDENTITY for local signer setup. Start with an ASCII letter or digit; use only ASCII letters, digits, spaces, periods, underscores or hyphens, with no trailing space." >&2
    exit 1
fi
# build.sh treats a 40-character hexadecimal SIGN_IDENTITY as a fingerprint.
if [[ ${#CERT_NAME} == 40 && "$CERT_NAME" =~ ^[[:xdigit:]]+$ ]]; then
    echo "Error: Invalid SIGN_IDENTITY for local signer setup. A name of 40 hexadecimal characters is reserved for fingerprint selection in ./build.sh. Choose a different name." >&2
    exit 1
fi

KEYCHAIN_DIR="$HOME/Library/Keychains"
KEYCHAIN="$KEYCHAIN_DIR/login.keychain-db"

# Prefer macOS built-in LibreSSL (/usr/bin/openssl) because OpenSSL 3+/4+
# defaults to PBES2/AES-256 PKCS#12 archives that macOS `security import` rejects.
if [[ -x /usr/bin/openssl ]]; then
    OPENSSL_BIN="/usr/bin/openssl"
else
    OPENSSL_BIN="$(command -v openssl || echo /opt/homebrew/bin/openssl)"
fi

if [[ ! -x "$OPENSSL_BIN" ]]; then
    echo "Error: openssl not found." >&2
    exit 1
fi

# Like build.sh, match the exact name and use distinct certificate fingerprints.
matching_signing_fingerprints() {
    CERT_NAME="$CERT_NAME" awk -v include_invalid="${1:-0}" '
        BEGIN { name = "\"" ENVIRON["CERT_NAME"] "\"" }
        $1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[[:xdigit:]]+$/ {
            fingerprint = toupper($2)
            sub(/^[[:space:]]*[0-9]+\)[[:space:]]+[[:xdigit:]]+[[:space:]]+/, "")
            sub(/[[:space:]]+$/, "")
            if (($0 == name || (include_invalid && index($0, name " (") == 1 && $0 ~ /\)$/)) &&
                !seen[fingerprint]++) print fingerprint
        }
    '
}

verify_signing_identity() {
    local failure="$1" expected="${2:-}" identities fingerprints
    if ! identities="$(security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null)"; then
        echo "$failure" >&2
        return 1
    fi
    fingerprints="$(matching_signing_fingerprints <<<"$identities")" || return
    if [[ "$fingerprints" == *$'\n'* ]]; then
        echo "Error: Signing identity '$CERT_NAME' is ambiguous in $KEYCHAIN." >&2
        return 1
    fi
    if [[ -z "$fingerprints" || ( -n "$expected" && "$fingerprints" != "$expected" ) ]]; then
        echo "$failure" >&2
        return 1
    fi
    printf '%s\n' "$identities"
}

# Serialize setup for the login keychain, even from separate source trees.
# Bash retains the directory lock from the first lookup through EXIT cleanup.
exec 9< "$KEYCHAIN_DIR"
/usr/bin/perl -MFcntl=:flock -e '
    open my $directory, "<&=9" or die "Cannot use the keychain directory handle: $!\n";
    flock $directory, LOCK_EX or die "Cannot lock the keychain directory: $!\n";
'

if ! EXISTING_IDS="$(security find-identity -v -p codesigning "$KEYCHAIN" 2>/dev/null)"; then
    echo "Error: Could not list signing identities in $KEYCHAIN." >&2
    exit 1
fi
EXISTING_FINGERPRINTS="$(matching_signing_fingerprints <<<"$EXISTING_IDS")"
if [[ "$EXISTING_FINGERPRINTS" == *$'\n'* ]]; then
    echo "Error: Signing identity '$CERT_NAME' is ambiguous in $KEYCHAIN. Specify the intended fingerprint in SIGN_IDENTITY when running ./build.sh." >&2
    exit 1
fi
if [[ -n "$EXISTING_FINGERPRINTS" ]]; then
    echo "Code signing identity '$CERT_NAME' already exists in $KEYCHAIN."
    exit 0
fi

# Find-certificate returns partial common-name matches. An unsuccessful search
# only establishes absence for errSecItemNotFound (-25300, shell exit 44)
# with no results; other failures leave it unknown.
CERT_LOOKUP_STATUS=0
EXISTING_CERT_PEM="$(security find-certificate -a -c "$CERT_NAME" -p "$KEYCHAIN" 2>/dev/null)" || CERT_LOOKUP_STATUS=$?
if [[ "$CERT_LOOKUP_STATUS" != 0 && ( "$CERT_LOOKUP_STATUS" != 44 || -n "$EXISTING_CERT_PEM" ) ]]; then
    echo "Error: Could not look up certificate '$CERT_NAME' in $KEYCHAIN (security exited $CERT_LOOKUP_STATUS)." >&2
    exit 1
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

RECOVERY_FINGERPRINT=
if [[ -n "$EXISTING_CERT_PEM" ]]; then
    if ! ALL_CODESIGN_IDS="$(security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null)"; then
        echo "Error: Could not list signing identities in $KEYCHAIN." >&2
        exit 1
    fi
    RECOVERY_FINGERPRINT="$(matching_signing_fingerprints 1 <<<"$ALL_CODESIGN_IDS")"
    if [[ "$RECOVERY_FINGERPRINT" == *$'\n'* ]]; then
        echo "Error: Signing identity '$CERT_NAME' is ambiguous in $KEYCHAIN." >&2
        exit 1
    fi

    # Split the PEM stream; x509 would otherwise read only the first certificate.
    if ! (cd "$TMP_DIR" && awk '
        /^-----BEGIN CERTIFICATE-----$/ {
            if (file != "") exit 1
            file = "candidate-" ++n ".pem"
        }
        file != "" { print > file }
        /^-----END CERTIFICATE-----$/ && file != "" { close(file); file = "" }
        END { if (!n || file != "") exit 1 }
    ' <<<"$EXISTING_CERT_PEM"); then
        echo "Error: Could not inspect certificates returned for '$CERT_NAME' in $KEYCHAIN." >&2
        exit 1
    fi

    if [[ -z "$RECOVERY_FINGERPRINT" ]]; then
        for candidate in "$TMP_DIR"/candidate-*.pem; do
            # RFC2253 separates attributes with unescaped commas and plus signs.
            # Decode escapes before comparing the common name as literal text.
            if ! subject="$("$OPENSSL_BIN" x509 -subject -nameopt RFC2253 -noout -in "$candidate" 2>/dev/null)" ||
               ! exact_match="$(CERT_NAME="$CERT_NAME" /usr/bin/perl -ne '
                    s/^subject=[ \t]*// or exit 1;
                    chomp;
                    while (/(?:\\.|[^\\,+])+/g) {
                        my $attribute = $&;
                        next unless $attribute =~ s/^CN=//;
                        $attribute =~ s/\\(?:([[:xdigit:]]{2})|(.))/defined($1) ? chr(hex($1)) : $2/ge;
                        if ($attribute eq $ENV{CERT_NAME}) { print "match\n"; last }
                    }
               ' <<<"$subject")"; then
                echo "Error: Could not inspect certificates returned for '$CERT_NAME' in $KEYCHAIN." >&2
                exit 1
            fi
            if [[ -n "$exact_match" ]]; then
                echo "Error: Found certificate '$CERT_NAME' in $KEYCHAIN without a matching private key." >&2
                echo "Remove the exact-name stale certificate in Keychain Access and re-run ./setup-signing-cert.sh." >&2
                exit 1
            fi
        done
    fi
fi

# Recover the certificate by the key-backed identity's fingerprint.
if [[ -n "$RECOVERY_FINGERPRINT" ]]; then
    RECOVERY_CERT=
    for candidate in "$TMP_DIR"/candidate-*.pem; do
        [[ -f "$candidate" ]] || break
        # security find-identity identifies certificates by their SHA-1 fingerprint.
        if digest="$("$OPENSSL_BIN" x509 -noout -sha1 -fingerprint -in "$candidate" 2>/dev/null)"; then
            fingerprint="${digest#*=}"
            fingerprint="$(tr '[:lower:]' '[:upper:]' <<<"${fingerprint//:/}")"
            if [[ "$fingerprint" == "$RECOVERY_FINGERPRINT" ]]; then
                RECOVERY_CERT="$candidate"
                break
            fi
        fi
    done
    if [[ -z "$RECOVERY_CERT" ]]; then
        echo "Error: Could not find the certificate for signing identity '$CERT_NAME' in $KEYCHAIN." >&2
        exit 1
    fi
    if ! "$OPENSSL_BIN" x509 -checkend 0 -noout -in "$RECOVERY_CERT" >/dev/null 2>&1; then
        echo "Error: Existing certificate '$CERT_NAME' in $KEYCHAIN is expired." >&2
        echo "Remove the expired certificate in Keychain Access (or run: security delete-certificate -c \"$CERT_NAME\" \"$KEYCHAIN\") and re-run ./setup-signing-cert.sh." >&2
        exit 1
    fi
    echo "Found existing untrusted certificate '$CERT_NAME' in $KEYCHAIN; requesting trust..."
    security add-trusted-cert -p codeSign -k "$KEYCHAIN" "$RECOVERY_CERT"
    verify_signing_identity "Error: '$CERT_NAME' was not trusted as a valid codesigning identity." "$RECOVERY_FINGERPRINT"
    exit 0
fi

P12_PASS="$("$OPENSSL_BIN" rand -hex 16)"

cat > "$TMP_DIR/openssl.cnf" <<EOF
[ req ]
default_bits       = 2048
distinguished_name = req_distinguished_name
x509_extensions    = v3_codesign
prompt             = no

[ req_distinguished_name ]
CN = $CERT_NAME

[ v3_codesign ]
basicConstraints       = critical,CA:FALSE
keyUsage               = critical,digitalSignature
extendedKeyUsage       = codeSigning
subjectKeyIdentifier   = hash
authorityKeyIdentifier = keyid:always,issuer
EOF

"$OPENSSL_BIN" req -x509 -newkey rsa:2048 -nodes \
    -keyout "$TMP_DIR/key.pem" \
    -out "$TMP_DIR/cert.pem" \
    -days 3650 \
    -config "$TMP_DIR/openssl.cnf"

PKCS12_EXTRA_ARGS=()
OPENSSL_VER="$("$OPENSSL_BIN" version)"
if [[ "$OPENSSL_VER" =~ ^OpenSSL\ ([3-9]|[1-9][0-9]+)\. ]]; then
    PKCS12_EXTRA_ARGS=(-legacy)
fi

"$OPENSSL_BIN" pkcs12 -export \
    -out "$TMP_DIR/cert.p12" \
    -inkey "$TMP_DIR/key.pem" \
    -in "$TMP_DIR/cert.pem" \
    -name "$CERT_NAME" \
    -passout "pass:$P12_PASS" \
    ${PKCS12_EXTRA_ARGS[@]+"${PKCS12_EXTRA_ARGS[@]}"}

echo "Importing code signing identity '$CERT_NAME' into $KEYCHAIN..."
security import "$TMP_DIR/cert.p12" \
    -k "$KEYCHAIN" \
    -P "$P12_PASS" \
    -T /usr/bin/codesign \
    -T /usr/bin/security

echo "Trusting '$CERT_NAME' for code signing (macOS may prompt for your password or Touch ID once)..."
security add-trusted-cert -p codeSign -k "$KEYCHAIN" "$TMP_DIR/cert.pem"

FINAL_IDS="$(verify_signing_identity "Error: '$CERT_NAME' was not registered as a valid codesigning identity.")"

echo "Done. Available code signing identities:"
printf '%s\n' "$FINAL_IDS"
