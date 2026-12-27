# Shared signing policy for build.sh and package-dmg.sh.
DOORAY_LOCAL_SIGNER='DoorayBoard Local Signer'

matching_signing_identities() {
    SIGN_IDENTITY="$1" awk '
        BEGIN {
            identity = ENVIRON["SIGN_IDENTITY"]
            by_hash = length(identity) == 40 && identity ~ /^[[:xdigit:]]+$/
            name = "\"" identity "\""
        }
        $1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[[:xdigit:]]+$/ {
            fingerprint = toupper($2)
            sub(/^[[:space:]]*[0-9]+\)[[:space:]]+[[:xdigit:]]+[[:space:]]+/, "")
            if ((by_hash ? fingerprint == toupper(identity) : $0 == name) && !seen[fingerprint]++)
                print fingerprint, ($0 ~ /^"Developer ID Application:/ ? "developer-id" : "other")
        }
    '
}

# Set SIGN_HASH, SIGN_KIND and SIGN_KEYCHAIN for the resolved identity.
resolve_signing_identity() {
    local identity=$1 login_keychain keychain scope identities match
    local -a keychain_scopes
    SIGN_HASH=-
    SIGN_KIND=ad-hoc
    SIGN_KEYCHAIN=
    [[ "$identity" != - ]] || return 0

    login_keychain="$HOME/Library/Keychains/login.keychain-db"
    # Setup can put a signer in the login keychain even when it is not on the
    # search list. For the default local name, consult the login keychain first.
    keychain_scopes=("" "$login_keychain")
    if [[ "$identity" == "$DOORAY_LOCAL_SIGNER" ]]; then
        keychain_scopes=("$login_keychain" "")
    fi
    for keychain in "${keychain_scopes[@]}"; do
        if ! identities="$(security find-identity -v -p codesigning ${keychain:+"$keychain"} 2>/dev/null)"; then
            scope='keychain search list'
            if [[ -n "$keychain" ]]; then scope='login keychain'; fi
            echo "Error: Could not list signing identities in the $scope." >&2
            return 1
        fi
        match="$(matching_signing_identities "$identity" <<<"$identities")"
        [[ -n "$match" ]] || continue
        if [[ "$match" == *$'\n'* ]]; then
            echo "Error: Signing identity '$identity' is ambiguous. Specify the intended fingerprint in SIGN_IDENTITY." >&2
            return 1
        fi
        read -r SIGN_HASH SIGN_KIND <<<"$match"
        SIGN_KEYCHAIN="$keychain"
        return 0
    done
    echo "Error: Signing identity '$identity' not found. Run ./setup-signing-cert.sh for the local signer, or explicitly use SIGN_IDENTITY=- for ad-hoc signing." >&2
    return 1
}
