#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run build.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

physical_dir() {
    case "$1" in /*) ;; *) set -- "./$1" ;; esac
    # The suffix prevents command substitution from stripping path newlines.
    CDPATH= cd -P -- "$1" && printf '%s.' "$PWD"
}

case "${BASH_SOURCE[0]}" in
    */*) SCRIPT_DIR="${BASH_SOURCE[0]%/*}"; SCRIPT_DIR="${SCRIPT_DIR:-/}" ;;
    *) SCRIPT_DIR=. ;;
esac
SCRIPT_DIR="$(physical_dir "$SCRIPT_DIR")"
SCRIPT_DIR="${SCRIPT_DIR%.}"
VERSION="$(
    awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$SCRIPT_DIR/Sources/DoorayBoardCore/DomainModels.swift"
)"
if [[ -z "$VERSION" ]]; then
    echo "Error: Could not parse appVersion from DomainModels.swift" >&2
    exit 1
fi
LOCAL_SIGNER="DoorayBoard Local Signer"
SIGN_IDENTITY="${SIGN_IDENTITY:-$LOCAL_SIGNER}"
SIGN_HASH="-"
SIGN_OPTIONS=(--force --deep)

matching_signing_fingerprints() {
    SIGN_IDENTITY="$SIGN_IDENTITY" awk '
        BEGIN {
            identity = ENVIRON["SIGN_IDENTITY"]
            by_hash = length(identity) == 40 && identity ~ /^[[:xdigit:]]+$/
            name = "\"" identity "\""
        }
        $1 ~ /^[0-9]+\)$/ && length($2) == 40 && $2 ~ /^[[:xdigit:]]+$/ {
            fingerprint = toupper($2)
            sub(/^[[:space:]]*[0-9]+\)[[:space:]]+[[:xdigit:]]+[[:space:]]+/, "")
            if ((by_hash ? fingerprint == toupper(identity) : $0 == name) && !seen[fingerprint]++)
                print fingerprint
        }
    '
}

if [[ "$SIGN_IDENTITY" != "-" ]]; then
    LOGIN_KEYCHAIN="$HOME/Library/Keychains/login.keychain-db"
    # Keep the usual search list first for explicit signers, but setup can put
    # a custom signer in the login keychain even when it is not on that list.
    KEYCHAIN_SCOPES=("" "$LOGIN_KEYCHAIN")
    if [[ "$SIGN_IDENTITY" == "$LOCAL_SIGNER" ]]; then
        KEYCHAIN_SCOPES=("$LOGIN_KEYCHAIN" "")
    fi
    for keychain in "${KEYCHAIN_SCOPES[@]}"; do
        if ! CODESIGN_IDS="$(security find-identity -v -p codesigning ${keychain:+"$keychain"} 2>/dev/null)"; then
            scope="keychain search list"
            if [[ -n "$keychain" ]]; then scope="login keychain"; fi
            echo "Error: Could not list signing identities in the $scope." >&2
            exit 1
        fi
        SIGN_HASH="$(matching_signing_fingerprints <<<"$CODESIGN_IDS")"
        if [[ -n "$SIGN_HASH" ]]; then
            if [[ -n "$keychain" ]]; then SIGN_OPTIONS+=(--keychain "$keychain"); fi
            break
        fi
    done
    if [[ -z "$SIGN_HASH" ]]; then
        echo "Error: Signing identity '$SIGN_IDENTITY' not found. Run ./setup-signing-cert.sh for the local signer, or explicitly use SIGN_IDENTITY=- for ad-hoc signing." >&2
        exit 1
    fi
    if [[ "$SIGN_HASH" == *$'\n'* ]]; then
        echo "Error: Signing identity '$SIGN_IDENTITY' is ambiguous. Specify the intended fingerprint in SIGN_IDENTITY." >&2
        exit 1
    fi
fi

APP_PARENT="${APP_PARENT:-/Applications}"
mkdir -p -- "$APP_PARENT"
APP_PARENT="$(physical_dir "$APP_PARENT")"
APP_PARENT="${APP_PARENT%.}"
APP_DIR="$APP_PARENT/DoorayBoard.app"
BUNDLE_ID="io.github.ddangjin.dooray-board"
WORK_DIR="$(mktemp -d "$APP_PARENT/.dooray-board-install.XXXXXX")"
STAGED_APP="$WORK_DIR/DoorayBoard.app"
BACKUP_APP="$WORK_DIR/Previous.app"
MACOS_DIR="$STAGED_APP/Contents/MacOS"
RES_DIR="$STAGED_APP/Contents/Resources"
TMP_ICONSET_DIR="$WORK_DIR/AppIcon.iconset"
installing=false
installed=false
staged_identity=

cleanup_install() {
    local status=$?
    trap - EXIT
    trap '' HUP INT TERM

    if ! $installed; then
        # Check the paths as a signal can arrive immediately after either move.
        if $installing && [[ ! -e "$STAGED_APP" && ( -e "$APP_DIR" || -L "$APP_DIR" ) ]]; then
            if [[ -L "$APP_DIR" || "$(stat -f '%d:%i' -- "$APP_DIR" 2>/dev/null)" != "$staged_identity" ]]; then
                echo "Error: Refusing to roll back a different item at $APP_DIR. Installation workspace preserved at $WORK_DIR." >&2
                exit 1
            fi
            if ! rm -rf "$APP_DIR"; then
                echo "Error: Could not remove the failed installation at $APP_DIR." >&2
                status=1
            fi
        fi
        if [[ -e "$BACKUP_APP" ]]; then
            if [[ -e "$APP_DIR" || -L "$APP_DIR" ]] || ! mv -h "$BACKUP_APP" "$APP_DIR"; then
                echo "Error: Could not restore the previous installation. Backup preserved at $BACKUP_APP." >&2
                exit 1
            fi
        fi
    fi
    if ! rm -rf "$WORK_DIR"; then
        echo "Warning: Could not clean up the installation workspace at $WORK_DIR." >&2
    fi
    exit "$status"
}
trap cleanup_install EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$MACOS_DIR" "$RES_DIR"

echo "Compiling DoorayBoard (SwiftPM release)..."
swift build --package-path "$SCRIPT_DIR" -c release -Xswiftc -warnings-as-errors
RELEASE_BIN_DIR="$(swift build --package-path "$SCRIPT_DIR" -c release --show-bin-path && printf '.')"
RELEASE_BIN_DIR="${RELEASE_BIN_DIR%.}"
RELEASE_BIN_DIR="${RELEASE_BIN_DIR%$'\n'}"
cp "$RELEASE_BIN_DIR/DoorayBoard" "$MACOS_DIR/DoorayBoard"
chmod +x "$MACOS_DIR/DoorayBoard"

cat > "$STAGED_APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>ko</string>
    <key>CFBundleExecutable</key>
    <string>DoorayBoard</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>DoorayBoard</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

if [[ -x "$RELEASE_BIN_DIR/DoorayBoardScreenshots" ]]; then
    "$RELEASE_BIN_DIR/DoorayBoardScreenshots" --generate-icon "$TMP_ICONSET_DIR"
    iconutil -c icns "$TMP_ICONSET_DIR" -o "$RES_DIR/AppIcon.icns"
fi

if [[ "$SIGN_IDENTITY" == Developer\ ID\ Application* ]]; then
    SIGN_OPTIONS+=(--options runtime --timestamp)
fi
codesign "${SIGN_OPTIONS[@]}" --sign "$SIGN_HASH" "$STAGED_APP"
if [[ "$SIGN_HASH" == "-" ]]; then
    echo "Signed with ad-hoc identity (run ./setup-signing-cert.sh to preserve TCC across rebuilds)"
else
    echo "Signed with certificate: $SIGN_IDENTITY ($SIGN_HASH)"
fi
codesign --verify --deep --strict "$STAGED_APP"

plist_string_matches() {
    # Compare bytes directly; command substitution strips trailing newlines.
    plutil -extract "$2" raw -expect string -n -o - "$1" 2>/dev/null |
        cmp -s - <(printf '%s' "$3")
}

staged_plist="$STAGED_APP/Contents/Info.plist"
if ! plist_string_matches "$staged_plist" CFBundleIdentifier "$BUNDLE_ID" ||
   ! plist_string_matches "$staged_plist" CFBundleShortVersionString "$VERSION" ||
   ! plist_string_matches "$staged_plist" CFBundleVersion "$VERSION"; then
    echo "Error: The staged bundle identifier or version does not match the build. The installed app was not replaced." >&2
    exit 1
fi
# Validate the executable we will install, not the replaceable SwiftPM output.
if ! built_version="$("$MACOS_DIR/DoorayBoard" --version)" || [[ "$built_version" != "DoorayBoard $VERSION" ]]; then
    echo "Error: The built executable does not match the source version $VERSION. Rebuild before installing." >&2
    exit 1
fi
staged_identity="$(stat -f '%d:%i' -- "$STAGED_APP")"

# All writers lock the destination directory, even from separate source trees.
# Bash holds the descriptor until EXIT cleanup (including rollback) finishes.
exec 9< "$APP_PARENT"
/usr/bin/perl -MFcntl=:flock -e '
    open my $directory, "<&=9" or die "Cannot use the installation directory handle: $!\n";
    flock $directory, LOCK_EX or die "Cannot lock the installation directory: $!\n";
'

if [[ -e "$APP_DIR" || -L "$APP_DIR" ]]; then
    # Match the LaunchAgent scripts: linked metadata or executable paths do not identify an installed bundle.
    if [[ -L "$APP_DIR" || ! -d "$APP_DIR" || -L "$APP_DIR/Contents" ||
          -L "$APP_DIR/Contents/Info.plist" || -L "$APP_DIR/Contents/MacOS" ||
          -L "$APP_DIR/Contents/MacOS/DoorayBoard" ]] ||
        ! plist_string_matches "$APP_DIR/Contents/Info.plist" CFBundleIdentifier "$BUNDLE_ID"; then
        echo "Error: Refusing to replace a symbolic link or an unrelated item at $APP_DIR." >&2
        exit 1
    fi
    mv -h "$APP_DIR" "$BACKUP_APP"
fi
installing=true
mv -h "$STAGED_APP" "$APP_DIR"
codesign --verify --deep --strict "$APP_DIR"
touch "$APP_DIR"
installed=true

LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ "$APP_PARENT" == /Applications && -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$APP_DIR" >/dev/null 2>&1 || true
fi

echo "Built and signed: $APP_DIR"
