#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="/Applications/DoorayBoard.app"
MACOS_DIR="$APP_DIR/Contents/MacOS"
RES_DIR="$APP_DIR/Contents/Resources"
BIN_PATH="$MACOS_DIR/DoorayBoard"
DOORAY_ICON="/Applications/Dooray Messenger.app/Contents/Resources/electron.icns"
SIGN_IDENTITY="${SIGN_IDENTITY:-DoorayBoard Local Signer}"

mkdir -p "$MACOS_DIR" "$RES_DIR"

echo "Compiling DoorayBoard..."
swiftc -O \
    "$SCRIPT_DIR/Sources/main.swift" \
    -o "$BIN_PATH" \
    -framework AppKit \
    -framework Foundation \
    -lsqlite3

cat > "$APP_DIR/Contents/Info.plist" <<'EOF'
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
    <string>1.1.0</string>
    <key>CFBundleVersion</key>
    <string>1.1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

if [[ -f "$DOORAY_ICON" ]]; then
    cp -f "$DOORAY_ICON" "$RES_DIR/AppIcon.icns"
fi

CODESIGN_IDS="$(security find-identity -v -p codesigning 2>/dev/null || true)"
if grep -Fq "\"$SIGN_IDENTITY\"" <<<"$CODESIGN_IDS"; then
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
    echo "Signed with certificate: $SIGN_IDENTITY"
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
