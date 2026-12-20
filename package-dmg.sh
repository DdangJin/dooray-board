#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run package-dmg.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="${OUTPUT_DIR:-$SCRIPT_DIR/dist}"
DMG_UNIVERSAL="${DMG_UNIVERSAL:-1}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

VERSION="$(
    awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$SCRIPT_DIR/Sources/DoorayBoardCore/DomainModels.swift"
)"
if [[ -z "$VERSION" ]]; then
    echo "Error: Could not parse appVersion from DomainModels.swift" >&2
    exit 1
fi

STAGE_PARENT="$(mktemp -d "${TMPDIR:-/tmp}/dooray-board-dmg.XXXXXX")"
PUBLISH_DIR=
replacing=false
published=false

restore_artifact() {
    local name="$1" target="$OUTPUT_DIR/$1" backup="$PUBLISH_DIR/backup/$1"
    # A signal may arrive between a successful move and the next shell command.
    if [[ ! -e "$PUBLISH_DIR/$name" ]] && ! rm -f "$target"; then
        echo "Error: Could not remove the incomplete publication at $target." >&2
        if [[ -e "$backup" ]]; then
            echo "Backup preserved at $backup." >&2
        fi
        return 1
    fi
    if [[ -e "$backup" ]]; then
        if [[ -e "$target" || -L "$target" ]] || ! mv -h "$backup" "$target"; then
            echo "Error: Could not restore $target. Backup preserved at $backup." >&2
            return 1
        fi
    fi
}

cleanup() {
    local status=$? restored=true
    trap - EXIT
    trap '' HUP INT TERM
    if $replacing && ! $published; then
        restore_artifact "$DMG_FILENAME" || restored=false
        restore_artifact "$CHECKSUM_FILENAME" || restored=false
    fi
    if ! $restored; then
        status=1
    elif [[ -n "$PUBLISH_DIR" ]]; then
        rm -rf "$PUBLISH_DIR" || status=1
    fi
    rm -rf "$STAGE_PARENT" || status=1
    # Once committed, a cleanup error cannot turn a published pair into a failed run.
    if $published; then
        exit 0
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

HOST_ARCH="$(uname -m)"
build_slice() {
    local arch="$1" dir="$2" bin
    local build=(swift build --package-path "$SCRIPT_DIR" -c release)
    echo "Building ${arch} Binary v${VERSION}..."
    if [[ "$arch" == "$HOST_ARCH" ]]; then
        "${build[@]}" -Xswiftc -warnings-as-errors
    else
        # SwiftPM can share the host output directory across triples.
        build+=(--scratch-path "$SCRIPT_DIR/.build/cross-$arch" --triple "$arch-apple-macosx")
        "${build[@]}" --product DoorayBoard -Xswiftc -warnings-as-errors
    fi
    bin="$("${build[@]}" --show-bin-path)"
    mkdir -p "$dir"
    cp "$bin/DoorayBoard" "$dir/DoorayBoard.$arch"
    if [[ "$arch" == "$HOST_ARCH" ]]; then
        "$bin/DoorayBoardScreenshots" --generate-icon "$STAGE_PARENT/AppIcon.iconset"
        iconutil -c icns "$STAGE_PARENT/AppIcon.iconset" -o "$dir/AppIcon.icns"
    fi
}

SLICES="$STAGE_PARENT/slices"
case "${1:-}" in
    --build-slice)
        if [[ $# != 3 || ( "$2" != arm64 && "$2" != x86_64 ) || -z "$3" ]]; then
            echo "Usage: $0 --build-slice <arm64|x86_64> <output-directory>" >&2
            exit 2
        fi
        build_slice "$2" "$3"
        exit 0
        ;;
    --from-slices)
        if [[ $# != 2 || ! -d "$2" ]]; then
            echo "Usage: $0 --from-slices <input-directory>" >&2
            exit 2
        fi
        SLICES="$2"
        DMG_UNIVERSAL=1
        ;;
    "")
        build_slice "$HOST_ARCH" "$SLICES"
        if [[ "$DMG_UNIVERSAL" == 1 ]]; then
            case "$HOST_ARCH" in
                arm64) build_slice x86_64 "$SLICES" ;;
                x86_64) build_slice arm64 "$SLICES" ;;
                *) echo "Unsupported Universal build host: $HOST_ARCH" >&2; exit 1 ;;
            esac
        fi
        ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
esac

STAGE_DIR="$STAGE_PARENT/dmg-root"
APP_NAME="DoorayBoard.app"
APP_DIR="$STAGE_DIR/$APP_NAME"
MACOS_DIR="$APP_DIR/Contents/MacOS"
RES_DIR="$APP_DIR/Contents/Resources"
mkdir -p "$MACOS_DIR" "$RES_DIR"
cp "$SLICES/AppIcon.icns" "$RES_DIR/AppIcon.icns"

if [[ "$DMG_UNIVERSAL" == 1 ]]; then
    for arch in arm64 x86_64; do
        actual="$(lipo -archs "$SLICES/DoorayBoard.$arch")"
        if [[ "$actual" != "$arch" ]]; then
            echo "Expected $arch slice, got $actual" >&2
            exit 1
        fi
    done
    lipo -create "$SLICES/DoorayBoard.arm64" "$SLICES/DoorayBoard.x86_64" -output "$MACOS_DIR/DoorayBoard"
    for arch in arm64 x86_64; do
        lipo "$MACOS_DIR/DoorayBoard" -verify_arch "$arch"
    done
    ARCH_TAG="universal"
else
    cp "$SLICES/DoorayBoard.$HOST_ARCH" "$MACOS_DIR/DoorayBoard"
    ARCH_TAG="$HOST_ARCH"
fi
chmod +x "$MACOS_DIR/DoorayBoard"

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

echo "Signing $APP_NAME with identity: $SIGN_IDENTITY"
if [[ "$SIGN_IDENTITY" == Developer\ ID\ Application* ]]; then
    codesign --force --deep --options runtime --timestamp --sign "$SIGN_IDENTITY" "$APP_DIR"
else
    codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_DIR"
fi
codesign --verify --deep --strict "$APP_DIR"

ln -s /Applications "$STAGE_DIR/Applications"

cat > "$STAGE_DIR/처음 실행 안내.txt" <<'EOF'
DoorayBoard 설치 및 처음 실행 안내
==================================

1. 응용 프로그램 폴더로 설치 (필수)
   - DoorayBoard.app 아이콘을 같은 창에 있는 Applications(응용 프로그램) 폴더로 드래그하세요.
   - DMG 창 안에서 직접 실행하면 '로그인 시 자동 시작' 등록이 제한됩니다.

2. 처음 1회 macOS 보안 경고 해제 (Apple 미공증 무료 배포용)
   [방법 A — 클릭으로 해제 (추천)]
   1) 응용 프로그램 폴더의 DoorayBoard를 더블 클릭합니다.
   2) "확인되지 않은 개발자" 또는 "열 수 없음" 창이 뜨면 [완료]를 누릅니다.
   3) [시스템 설정] → [개인정보 보호 및 보안] 아래쪽의 DoorayBoard [그래도 열기]를 누릅니다.

   [방법 B — 터미널 1줄로 즉시 해제]
   xattr -d com.apple.quarantine /Applications/DoorayBoard.app

3. 초기 필수 설정 2가지 + 자동 시작
   - 실행 후 보드 중앙의 [전체 디스크 접근 권한 설정 열기] 버튼을 눌러 DoorayBoard를 허용하세요.
     (버전 업데이트 후 권한 오류가 다시 뜨면 목록에서 DoorayBoard를 '-'로 제거 후 '+'로 다시 추가하세요.)
   - 보드 우측 상단 [⚙ 설정 → 알림 필터 → 멘션 키워드 설정...]에서 본인 멘션 이름을 등록하세요.
   - 상단 메뉴 막대(🔔) → [로그인 시 자동 시작]을 켜면 Mac 로그인 시 자동으로 실행됩니다.
EOF

mkdir -p -- "$OUTPUT_DIR"
OUTPUT_DIR="$(CDPATH= cd -- "$OUTPUT_DIR" && pwd)"
DMG_FILENAME="DoorayBoard-${VERSION}-${ARCH_TAG}.dmg"
CHECKSUM_FILENAME=SHA256SUMS.txt
PUBLISH_DIR="$(mktemp -d "$OUTPUT_DIR/.dooray-board-package.XXXXXX")"
STAGED_DMG="$PUBLISH_DIR/$DMG_FILENAME"

echo "Creating compressed DMG: $OUTPUT_DIR/$DMG_FILENAME"
hdiutil create \
    -volname "DoorayBoard ${VERSION}" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$STAGED_DMG" >/dev/null

if [[ "$SIGN_IDENTITY" == Developer\ ID\ Application* ]]; then
    codesign --force --timestamp --sign "$SIGN_IDENTITY" "$STAGED_DMG"
    if [[ -n "$NOTARY_PROFILE" ]]; then
        echo "Notarizing DMG with keychain profile: $NOTARY_PROFILE"
        xcrun notarytool submit "$STAGED_DMG" --keychain-profile "$NOTARY_PROFILE" --wait
        xcrun stapler staple "$STAGED_DMG"
    fi
fi

hdiutil verify "$STAGED_DMG" >/dev/null
(
    cd "$PUBLISH_DIR"
    shasum -a 256 "$DMG_FILENAME" > "$CHECKSUM_FILENAME"
    shasum -a 256 -c "$CHECKSUM_FILENAME" >/dev/null
)

# Lock the existing output directory, not a replaceable artifact or PID file.
# flock belongs to the open file description shared with Perl. Bash keeps it
# through EXIT (including rollback); the kernel releases it on last close.
exec 9< "$OUTPUT_DIR"
/usr/bin/perl -MFcntl=:flock -e '
    open my $directory, "<&=9" or die "Cannot use the output directory handle: $!\n";
    flock $directory, LOCK_EX or die "Cannot lock the output directory: $!\n";
'

for name in "$DMG_FILENAME" "$CHECKSUM_FILENAME"; do
    target="$OUTPUT_DIR/$name"
    if [[ -L "$target" || ( -e "$target" && ! -f "$target" ) ]]; then
        echo "Error: Will not replace a non-regular artifact: $target." >&2
        exit 1
    fi
done

mkdir "$PUBLISH_DIR/backup"
replacing=true
# Each move stays on one filesystem; the pair is not a single atomic rename.
for name in "$DMG_FILENAME" "$CHECKSUM_FILENAME"; do
    if [[ -f "$OUTPUT_DIR/$name" ]]; then
        mv -h "$OUTPUT_DIR/$name" "$PUBLISH_DIR/backup/$name"
    fi
done
for name in "$DMG_FILENAME" "$CHECKSUM_FILENAME"; do
    mv -h "$PUBLISH_DIR/$name" "$OUTPUT_DIR/$name"
done

lipo -info "$MACOS_DIR/DoorayBoard"
ls -lh "$OUTPUT_DIR/$DMG_FILENAME"
cat "$OUTPUT_DIR/$CHECKSUM_FILENAME"
echo "Created verified DMG: $OUTPUT_DIR/$DMG_FILENAME"
published=true
