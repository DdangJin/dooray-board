#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run build.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VERSION="$(
    awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$SCRIPT_DIR/Sources/DoorayBoardCore/DomainModels.swift"
)"
if [[ -z "$VERSION" ]]; then
    echo "Error: Could not parse appVersion from DomainModels.swift" >&2
    exit 1
fi
APP_DIR="/Applications/DoorayBoard.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
RES_DIR="$APP_DIR/Contents/Resources"
BIN_PATH="$MACOS_DIR/DoorayBoard"
TMP_BIN_PATH="$MACOS_DIR/DoorayBoard.tmp"
TMP_ICONSET_PARENT="$(mktemp -d "${TMPDIR:-/tmp}/dooray-board-icon.XXXXXX")"
TMP_ICONSET_DIR="$TMP_ICONSET_PARENT/AppIcon.iconset"
trap 'rm -f "$TMP_BIN_PATH"; rm -rf "$TMP_ICONSET_PARENT"' EXIT
SIGN_IDENTITY="${SIGN_IDENTITY:-DoorayBoard Local Signer}"

mkdir -p "$MACOS_DIR" "$RES_DIR"
rm -f "$TMP_BIN_PATH"

echo "Compiling DoorayBoard (SwiftPM release)..."
swift build --package-path "$SCRIPT_DIR" -c release -Xswiftc -warnings-as-errors
RELEASE_BIN_DIR="$(swift build --package-path "$SCRIPT_DIR" -c release --show-bin-path)"
cp -f "$RELEASE_BIN_DIR/DoorayBoard" "$TMP_BIN_PATH"
chmod +x "$TMP_BIN_PATH"
mv -f "$TMP_BIN_PATH" "$BIN_PATH"

cat > "$APP_DIR/Contents/Info.plist" <<EOF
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
    <string>io.github.ddangjin.dooray-board</string>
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

CODESIGN_IDS="$(security find-identity -v -p codesigning 2>/dev/null || true)"
SIGN_HASH="$(
    printf '%s\n' "$CODESIGN_IDS" | awk -v id="$SIGN_IDENTITY" '
        index($0, "\"" id "\"") > 0 || $2 == id { print $2; exit }
    '
)"
if [[ -n "$SIGN_HASH" ]]; then
    if [[ "$SIGN_IDENTITY" == Developer\ ID\ Application* ]]; then
        codesign --force --deep --options runtime --timestamp --sign "$SIGN_HASH" "$APP_DIR"
    else
        codesign --force --deep --sign "$SIGN_HASH" "$APP_DIR"
    fi
    echo "Signed with certificate: $SIGN_IDENTITY ($SIGN_HASH)"
else
    codesign --force --deep --sign - "$APP_DIR"
    echo "Signed with ad-hoc identity (run ./setup-signing-cert.sh to preserve TCC across rebuilds)"
fi

codesign --verify --deep --strict "$APP_DIR"

touch "$APP_DIR"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$APP_DIR" >/dev/null 2>&1 || true
fi

echo "Built and signed: $APP_DIR"
