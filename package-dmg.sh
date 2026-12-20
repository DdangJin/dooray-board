#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run package-dmg.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

absolute_dir() {
    local dir="$1"
    [[ "$dir" == /* ]] || dir="./$dir"
    # The final dot protects trailing newlines from command substitution.
    CDPATH= cd -- "$dir" && printf '%s.' "$PWD"
}

script="${BASH_SOURCE[0]}"
[[ "$script" == */* ]] || script="./$script"
SCRIPT_DIR="$(absolute_dir "${script%/*}/")"
SCRIPT_DIR="${SCRIPT_DIR%.}"
OUTPUT_DIR="${OUTPUT_DIR:-$SCRIPT_DIR/dist}"
DMG_UNIVERSAL="${DMG_UNIVERSAL:-1}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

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

VERSION_SOURCE=Sources/DoorayBoardCore/DomainModels.swift
version_snapshot="$STAGE_PARENT/version-source"
mkdir -p "$version_snapshot/${VERSION_SOURCE%/*}"
cp "$SCRIPT_DIR/$VERSION_SOURCE" "$version_snapshot/$VERSION_SOURCE"
VERSION="$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$version_snapshot/$VERSION_SOURCE")"
if [[ -z "$VERSION" ]]; then
    echo "Error: Could not parse appVersion from DomainModels.swift" >&2
    exit 1
fi
version_entry="$(CDPATH= cd -- "$version_snapshot" && shasum -a 256 "$VERSION_SOURCE")"

# Hash paths and contents, not timestamps or Git metadata. For the initial ID,
# use the exact bytes that supplied VERSION, not a second read of the live file.
source_fingerprint() (
    cd "$SCRIPT_DIR" || exit 1
    {
        if [[ $# -eq 0 ]]; then
            shasum -a 256 "$VERSION_SOURCE"
        else
            printf '%s\n' "$1"
        fi &&
            shasum -a 256 Package.swift &&
            find -L Sources -type f ! -path "$VERSION_SOURCE" -exec shasum -a 256 {} +
    } | LC_ALL=C sort | shasum -a 256 | cut -d ' ' -f 1
)

slice_manifest() (
    local arch="$2"
    cd "$1" || exit 1
    printf 'source %s\n' "$SOURCE_ID"
    shasum -a 256 "DoorayBoard.$arch" || exit 1
    if [[ -f "AppIcon.$arch.icns" ]]; then
        shasum -a 256 "AppIcon.$arch.icns"
    fi
)

SOURCE_ID="$(source_fingerprint "$version_entry")"
HOST_ARCH="$(uname -m)"
build_slice() {
    local arch="$1" dir="$2" bin current_source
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
    mkdir -p -- "$dir"
    dir="$(absolute_dir "$dir")"
    dir="${dir%.}"
    if [[ "$arch" == "$HOST_ARCH" ]]; then
        "$bin/DoorayBoardScreenshots" --generate-icon "$STAGE_PARENT/AppIcon.iconset"
        iconutil -c icns "$STAGE_PARENT/AppIcon.iconset" -o "$STAGE_PARENT/AppIcon.$arch.icns"
    fi
    current_source="$(source_fingerprint)"
    if [[ "$current_source" != "$SOURCE_ID" ]]; then
        echo "Error: Source changed while building the $arch slice; rebuild from unchanged sources." >&2
        exit 1
    fi
    cp "$bin/DoorayBoard" "$dir/DoorayBoard.$arch"
    if [[ "$arch" == "$HOST_ARCH" ]]; then
        cp "$STAGE_PARENT/AppIcon.$arch.icns" "$dir/AppIcon.$arch.icns"
    else
        rm -f -- "$dir/AppIcon.$arch.icns"
    fi
    slice_manifest "$dir" "$arch" > "$dir/DoorayBoard.$arch.manifest"
}

SLICES="$STAGE_PARENT/slices"
slice_input=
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
        slice_input="$(absolute_dir "$2")"
        slice_input="${slice_input%.}"
        mkdir "$SLICES"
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

arches=("$HOST_ARCH")
if [[ "$DMG_UNIVERSAL" == 1 ]]; then
    arches=(arm64 x86_64)
fi
icon=''
input_dir="${slice_input:-$SLICES}"
for arch in "${arches[@]}"; do
    binary="DoorayBoard.$arch"
    manifest="$binary.manifest"
    arch_icon="AppIcon.$arch.icns"
    if [[ ! -f "$input_dir/$manifest" || ! -f "$input_dir/$binary" ]]; then
        echo "Error: Missing $arch slice or manifest; rebuild it with --build-slice." >&2
        exit 1
    fi
    # Validate and consume the same private bytes even if a slice is rebuilt.
    if [[ -n "$slice_input" ]]; then
        cp "$input_dir/$binary" "$input_dir/$manifest" "$SLICES/"
        if [[ -f "$input_dir/$arch_icon" ]]; then
            cp "$input_dir/$arch_icon" "$SLICES/"
        fi
    fi
    expected="$(slice_manifest "$SLICES" "$arch")"
    if [[ "$(< "$SLICES/$manifest")" != "$expected" ]]; then
        echo "Error: $arch slice does not match the current source or recorded files; rebuild it with --build-slice." >&2
        exit 1
    fi
    actual="$(lipo -archs "$SLICES/$binary")"
    if [[ "$actual" != "$arch" ]]; then
        echo "Expected $arch slice, got $actual" >&2
        exit 1
    fi
    if [[ -z "$icon" && -f "$SLICES/$arch_icon" ]]; then
        icon="$SLICES/$arch_icon"
    fi
done
if [[ -z "$icon" ]]; then
    echo "Error: Missing app icon; rebuild a slice on its native architecture." >&2
    exit 1
fi
cp "$icon" "$RES_DIR/AppIcon.icns"

if [[ "$DMG_UNIVERSAL" == 1 ]]; then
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
   - 보드 우측 상단의 ⚙ 설정에서 [세부 설정… → 알림 · 필터 → 멘션 키워드]를 열어 본인 멘션 키워드를 등록하세요.
   - 메뉴 막대(🔔)를 우클릭하고 [세부 설정… → 동작 · 시스템 → 로그인 시 자동 시작]을 켜세요.
EOF

mkdir -p -- "$OUTPUT_DIR"
OUTPUT_DIR="$(absolute_dir "$OUTPUT_DIR")"
OUTPUT_DIR="${OUTPUT_DIR%.}"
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
# Match GitHubReleaseUpdater.maxDMGBytes in the app.
DMG_BYTES="$(wc -c < "$STAGED_DMG")"
if (( DMG_BYTES > 50 * 1024 * 1024 )); then
    echo "Error: DMG exceeds the in-app updater's 50 MiB limit ($DMG_BYTES bytes)." >&2
    exit 1
fi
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
