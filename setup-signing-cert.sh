#!/usr/bin/env bash
set -euo pipefail

CERT_NAME="${SIGN_IDENTITY:-DoorayBoard Local Signer}"
KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"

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

if security find-identity -v -p codesigning "$KEYCHAIN" | grep -Fq "\"$CERT_NAME\""; then
    echo "Code signing identity '$CERT_NAME' already exists in $KEYCHAIN."
    exit 0
fi

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

P12_PASS="$(LC_ALL=C tr -dc 'A-Za-z0-9' </dev/urandom | head -c 24)"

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
if "$OPENSSL_BIN" version | grep -qiE "^OpenSSL [3-9]\."; then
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

echo "Done. Available code signing identities:"
security find-identity -v -p codesigning "$KEYCHAIN"

if ! security find-identity -v -p codesigning "$KEYCHAIN" | grep -Fq "\"$CERT_NAME\""; then
    echo "Error: '$CERT_NAME' was not registered as a valid codesigning identity." >&2
    exit 1
fi
