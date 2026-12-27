#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run package-dmg.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

case "${1-}" in
    --build-slice)
        if [[ $# != 3 || ( "$2" != arm64 && "$2" != x86_64 ) || -z "$3" ]]; then
            echo "Usage: $0 --build-slice <arm64|x86_64> <output-directory>" >&2
            exit 2
        fi
        ;;
    --from-slices)
        if [[ $# != 2 || ! -d "$2" ]]; then
            echo "Usage: $0 --from-slices <input-directory>" >&2
            exit 2
        fi
        ;;
    "")
        if [[ $# != 0 ]]; then
            echo "Usage: $0 [--build-slice <arm64|x86_64> <output-directory> | --from-slices <input-directory>]" >&2
            exit 2
        fi
        ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
esac

physical_dir() {
    local dir="$1"
    [[ "$dir" == /* ]] || dir="./$dir"
    # The final dot protects trailing newlines from command substitution.
    CDPATH= cd -P -- "$dir" && printf '%s.' "$PWD"
}

script="${BASH_SOURCE[0]}"
[[ "$script" == */* ]] || script="./$script"
SCRIPT_DIR="$(physical_dir "${script%/*}/")"
SCRIPT_DIR="${SCRIPT_DIR%.}"
source "$SCRIPT_DIR/lifecycle-paths.sh"
OUTPUT_DIR="${OUTPUT_DIR:-$SCRIPT_DIR/dist}"
DMG_UNIVERSAL="${DMG_UNIVERSAL:-1}"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
NOTARY_PROFILE="${NOTARY_PROFILE:-}"

STAGE_PARENT="$(mktemp -d "${TMPDIR:-/tmp}/dooray-board-dmg.XXXXXX")"
PUBLISH_DIR=
PUBLISH_OUTPUT=
replacing=false
published=false

lock_publish_output() {
    # Lock the existing directory, not a replaceable artifact or PID file.
    # Bash retains the lock through EXIT, including rollback.
    exec 9< "$PUBLISH_OUTPUT"
    /usr/bin/perl -MFcntl=:flock -e '
        open my $directory, "<&=9" or die "Cannot use the output directory handle: $!\n";
        flock $directory, LOCK_EX or die "Cannot lock the output directory: $!\n";
    '
}

replace_artifacts() {
    local i name target backup
    local -a previous_identities
    for ((i=0; i<${#artifact_names[@]}; i++)); do
        target="$PUBLISH_OUTPUT/${artifact_names[i]}"
        previous_identities[i]=
        if path_exists "$target"; then
            if [[ -L "$target" || ! -f "$target" ]] ||
                ! previous_identities[i]="$(path_identity "$target")"; then
                echo "Error: Will not replace a non-regular or unavailable artifact: $target." >&2
                return 1
            fi
        fi
    done

    mkdir "$PUBLISH_DIR/backup"
    replacing=true
    # These same-filesystem moves are individually atomic, not a group rename.
    for ((i=0; i<${#artifact_names[@]}; i++)); do
        if [[ -n "${previous_identities[i]}" ]]; then
            name="${artifact_names[i]}"
            target="$PUBLISH_OUTPUT/$name"
            backup="$PUBLISH_DIR/backup/$name"
            if ! path_matches_identity "$target" "${previous_identities[i]}"; then
                echo "Error: Artifact changed before backup at $target." >&2
                return 1
            fi
            rename_exclusively "$target" "$backup"
            if [[ ! -f "$backup" ]] || ! path_matches_identity "$backup" "${previous_identities[i]}"; then
                echo "Error: A different item was moved from $target; publication aborted." >&2
                return 1
            fi
        fi
    done
    for ((i=0; i<${#artifact_names[@]}; i++)); do
        # No staged identity means remove the old optional artifact.
        if [[ -n "${artifact_identities[i]}" ]]; then
            name="${artifact_names[i]}"
            rename_exclusively "$PUBLISH_DIR/$name" "$PUBLISH_OUTPUT/$name"
        fi
    done
}

verify_artifact_paths() {
    local i target identity
    for ((i=0; i<${#artifact_names[@]}; i++)); do
        target="$PUBLISH_OUTPUT/${artifact_names[i]}"
        identity="${artifact_identities[i]}"
        if { [[ -n "$identity" ]] && ! path_matches_identity "$target" "$identity"; } ||
            { [[ -z "$identity" ]] && path_exists "$target"; }; then
            echo "Error: Published artifact path changed at $target." >&2
            return 1
        fi
    done
}

restore_artifact() {
    local target="$PUBLISH_OUTPUT/$1" backup="$PUBLISH_DIR/backup/$1"
    local staged="$PUBLISH_DIR/$1" identity="$2"
    # A signal may arrive between a successful move and the next shell command.
    if [[ -n "$identity" ]] && ! path_exists "$staged" && path_exists "$target"; then
        # Move aside rather than unlink, and check what actually moved.
        if ! path_matches_identity "$target" "$identity" ||
            ! rename_exclusively "$target" "$staged"; then
            echo "Error: Could not safely withdraw the incomplete publication at $target." >&2
            return 1
        fi
        if ! path_matches_identity "$staged" "$identity"; then
            echo "Error: A different item was moved from $target during rollback." >&2
            rename_exclusively "$staged" "$target" || :
            return 1
        fi
    fi
    if path_exists "$backup" && ! rename_exclusively "$backup" "$target"; then
        echo "Error: Could not restore $target." >&2
        return 1
    fi
}

cleanup() {
    local status=$? restored=true i
    trap - EXIT
    trap '' HUP INT TERM
    if $replacing && ! $published; then
        for ((i=0; i<${#artifact_names[@]}; i++)); do
            if ! restore_artifact "${artifact_names[i]}" "${artifact_identities[i]}"; then
                restored=false
                if path_exists "$PUBLISH_DIR/backup/${artifact_names[i]}"; then
                    echo "Backup preserved at $PUBLISH_DIR/backup/${artifact_names[i]}." >&2
                fi
            fi
        done
    fi
    if ! $restored; then
        echo "Artifact workspace preserved at $PUBLISH_DIR." >&2
        status=1
    elif [[ -n "$PUBLISH_DIR" ]]; then
        rm -rf "$PUBLISH_DIR" || status=1
    fi
    rm -rf "$STAGE_PARENT" || status=1
    # Once committed, a cleanup error cannot turn a published set into a failed run.
    if $published; then
        exit 0
    fi
    exit "$status"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Compile and fingerprint the same private source tree. Checking the live tree
# before and after SwiftPM cannot see an edit that is reverted during compilation.
PACKAGE_DIR="$STAGE_PARENT/package"
mkdir "$PACKAGE_DIR"
cp -RL "$SCRIPT_DIR/Package.swift" "$SCRIPT_DIR/Sources" "$PACKAGE_DIR/"
if [[ "${1:-}" != --from-slices && -d "$SCRIPT_DIR/Tests" ]]; then
    cp -RL "$SCRIPT_DIR/Tests" "$PACKAGE_DIR/"
fi
VERSION="$(awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$PACKAGE_DIR/Sources/DoorayBoardCore/DomainModels.swift")"
if [[ -z "$VERSION" ]]; then
    echo "Error: Could not parse appVersion from DomainModels.swift" >&2
    exit 1
fi

# Hash relative paths and contents, not timestamps or Git metadata.
source_fingerprint() (
    cd "$PACKAGE_DIR" || exit 1
    find Package.swift Sources -type f -exec shasum -a 256 {} + |
        LC_ALL=C sort | shasum -a 256 | cut -d ' ' -f 1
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

SOURCE_ID="$(source_fingerprint)"
HOST_ARCH="$(uname -m)"
build_slice() {
    local arch="$1" dir="$2" bin
    # Keep each triple's outputs in the private tree; the environment can
    # otherwise override the scratch path and break slice provenance.
    unset SWIFTPM_BUILD_DIR
    local build=(swift build --package-path "$PACKAGE_DIR" -c release --scratch-path "$PACKAGE_DIR/.build/$arch")
    echo "Building ${arch} Binary v${VERSION}..."
    if [[ "$arch" == "$HOST_ARCH" ]]; then
        "${build[@]}" -Xswiftc -warnings-as-errors
    else
        build+=(--triple "$arch-apple-macosx")
        "${build[@]}" --product DoorayBoard -Xswiftc -warnings-as-errors
    fi
    bin="$("${build[@]}" --show-bin-path && printf '.')"
    bin="${bin%.}"
    bin="${bin%$'\n'}"
    if [[ "$arch" == "$HOST_ARCH" ]]; then
        "$bin/DoorayBoardScreenshots" --generate-icon "$STAGE_PARENT/AppIcon.iconset"
        iconutil -c icns "$STAGE_PARENT/AppIcon.iconset" -o "$dir/AppIcon.$arch.icns"
    fi
    cp "$bin/DoorayBoard" "$dir/DoorayBoard.$arch"
    slice_manifest "$dir" "$arch" > "$dir/DoorayBoard.$arch.manifest"
}

SLICES="$STAGE_PARENT/slices"
slice_input=
case "${1:-}" in
    --build-slice)
        arch="$2"
        mkdir -p -- "$3"
        PUBLISH_OUTPUT="$(physical_dir "$3")"
        PUBLISH_OUTPUT="${PUBLISH_OUTPUT%.}"
        # Record provenance on private bytes; never hash a shared output name.
        PUBLISH_DIR="$(mktemp -d "$PUBLISH_OUTPUT/.dooray-board-slice.XXXXXX")"
        build_slice "$arch" "$PUBLISH_DIR"
        lock_publish_output
        artifact_names=("DoorayBoard.$arch" "AppIcon.$arch.icns" "DoorayBoard.$arch.manifest")
        # Hold staged files open so a different item cannot reuse their inodes.
        exec 3< "$PUBLISH_DIR/DoorayBoard.$arch" 4< "$PUBLISH_DIR/DoorayBoard.$arch.manifest"
        artifact_identities[0]="$(path_identity "$PUBLISH_DIR/DoorayBoard.$arch")"
        artifact_identities[1]=
        if [[ -f "$PUBLISH_DIR/AppIcon.$arch.icns" ]]; then
            exec 5< "$PUBLISH_DIR/AppIcon.$arch.icns"
            artifact_identities[1]="$(path_identity "$PUBLISH_DIR/AppIcon.$arch.icns")"
        fi
        artifact_identities[2]="$(path_identity "$PUBLISH_DIR/DoorayBoard.$arch.manifest")"
        replace_artifacts
        verify_artifact_paths
        published=true
        exit 0
        ;;
    --from-slices)
        slice_input="$(physical_dir "$2")"
        slice_input="${slice_input%.}"
        mkdir "$SLICES"
        DMG_UNIVERSAL=1
        ;;
    "")
        mkdir "$SLICES"
        build_slice "$HOST_ARCH" "$SLICES"
        if [[ "$DMG_UNIVERSAL" == 1 ]]; then
            case "$HOST_ARCH" in
                arm64) build_slice x86_64 "$SLICES" ;;
                x86_64) build_slice arm64 "$SLICES" ;;
                *) echo "Unsupported Universal build host: $HOST_ARCH" >&2; exit 1 ;;
            esac
        fi
        ;;
esac

developer_id=false
sign_hash=-
if [[ "$SIGN_IDENTITY" != "-" ]]; then
    if ! identities="$(security find-identity -v -p codesigning 2>/dev/null)"; then
        echo "Error: Could not list valid code signing identities." >&2
        exit 1
    fi
    # Classify the resolved certificate and sign with its fingerprint, so a
    # name cannot classify one certificate and select a different one.
    signing_match="$(SIGN_IDENTITY="$SIGN_IDENTITY" awk '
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
    ' <<<"$identities")"
    if [[ -z "$signing_match" ]]; then
        echo "Error: Signing identity not found among valid code signing identities." >&2
        exit 1
    fi
    if [[ "$signing_match" == *$'\n'* ]]; then
        echo "Error: Signing identity is ambiguous. Specify the intended fingerprint in SIGN_IDENTITY." >&2
        exit 1
    fi
    read -r sign_hash sign_kind <<<"$signing_match"
    if [[ "$sign_kind" == developer-id ]]; then
        developer_id=true
    fi
fi
if [[ -n "$NOTARY_PROFILE" && "$developer_id" != true ]]; then
    echo "Error: NOTARY_PROFILE requires a Developer ID Application signing identity." >&2
    exit 1
fi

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
if $developer_id; then
    codesign --force --deep --options runtime --timestamp --sign "$sign_hash" "$APP_DIR"
else
    codesign --force --deep --sign "$sign_hash" "$APP_DIR"
fi
codesign --verify --deep --strict "$APP_DIR"

ln -s /Applications "$STAGE_DIR/Applications"

{
    cat <<'EOF'
DoorayBoard 설치 및 처음 실행 안내
==================================

1. 응용 프로그램 폴더로 설치 (필수)
   - DoorayBoard.app 아이콘을 같은 창에 있는 Applications(응용 프로그램) 폴더로 드래그하세요.
   - DMG 창 안에서 직접 실행하면 '로그인 시 자동 시작' 등록이 제한됩니다.

EOF
    if [[ -n "$NOTARY_PROFILE" ]]; then
        cat <<'EOF'
2. 처음 실행 (Apple 공증 배포용)
   - 응용 프로그램 폴더의 DoorayBoard를 더블 클릭합니다.
   - macOS가 보안 경고로 앱을 차단하면 실행을 중단하고 공식 배포처에서 받은 파일인지 확인하세요.
EOF
    else
        cat <<'EOF'
2. 처음 1회 macOS 보안 경고 해제 (Apple 미공증 무료 배포용)
   [방법 A — 클릭으로 해제 (추천)]
   1) 응용 프로그램 폴더의 DoorayBoard를 더블 클릭합니다.
   2) "확인되지 않은 개발자" 또는 "열 수 없음" 창이 뜨면 [완료]를 누릅니다.
   3) [시스템 설정] → [개인정보 보호 및 보안] 아래쪽의 DoorayBoard [그래도 열기]를 누릅니다.

   [방법 B — 터미널 1줄로 즉시 해제]
   xattr -d com.apple.quarantine /Applications/DoorayBoard.app
EOF
    fi
    cat <<'EOF'

3. 초기 필수 설정 2가지 + 자동 시작
   - 실행 후 보드 중앙의 [전체 디스크 접근 권한 설정 열기] 버튼을 눌러 DoorayBoard를 허용하세요.
     (버전 업데이트 후 권한 오류가 다시 뜨면 목록에서 DoorayBoard를 '-'로 제거 후 '+'로 다시 추가하세요.)
   - 보드 우측 상단의 ⚙ 설정에서 [세부 설정… → 알림 · 필터 → 멘션 키워드]를 열어 본인 멘션 키워드를 등록하세요.
   - 메뉴 막대(🔔)를 우클릭하고 [세부 설정… → 동작 · 시스템 → 로그인 시 자동 시작]을 켜세요.
EOF
} > "$STAGE_DIR/처음 실행 안내.txt"

mkdir -p -- "$OUTPUT_DIR"
OUTPUT_DIR="$(physical_dir "$OUTPUT_DIR")"
OUTPUT_DIR="${OUTPUT_DIR%.}"
DMG_FILENAME="DoorayBoard-${VERSION}-${ARCH_TAG}.dmg"
# The updater and release workflow reserve SHA256SUMS.txt for the Universal image.
CHECKSUM_FILENAME=SHA256SUMS.txt
if [[ "$ARCH_TAG" != universal ]]; then
    CHECKSUM_FILENAME="SHA256SUMS-$ARCH_TAG.txt"
fi
PUBLISH_DIR="$(mktemp -d "$OUTPUT_DIR/.dooray-board-package.XXXXXX")"
STAGED_DMG="$PUBLISH_DIR/$DMG_FILENAME"

echo "Creating compressed DMG: $OUTPUT_DIR/$DMG_FILENAME"
hdiutil create \
    -volname "DoorayBoard ${VERSION}" \
    -srcfolder "$STAGE_DIR" \
    -ov \
    -format UDZO \
    "$STAGED_DMG" >/dev/null

if $developer_id; then
    codesign --force --timestamp --sign "$sign_hash" "$STAGED_DMG"
fi
if [[ -n "$NOTARY_PROFILE" ]]; then
    echo "Notarizing DMG with keychain profile: $NOTARY_PROFILE"
    xcrun notarytool submit "$STAGED_DMG" --keychain-profile "$NOTARY_PROFILE" --wait
    xcrun stapler staple "$STAGED_DMG"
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

PUBLISH_OUTPUT="$OUTPUT_DIR"
lock_publish_output

artifact_names=("$DMG_FILENAME" "$CHECKSUM_FILENAME")

# Keep both files open until cleanup so a replacement cannot reuse either inode.
exec 3< "$STAGED_DMG" 4< "$PUBLISH_DIR/$CHECKSUM_FILENAME"
artifact_identities[0]="$(path_identity "$STAGED_DMG")"
artifact_identities[1]="$(path_identity "$PUBLISH_DIR/$CHECKSUM_FILENAME")"
replace_artifacts

lipo -info "$MACOS_DIR/DoorayBoard"
ls -ldh "$OUTPUT_DIR/$DMG_FILENAME"
cat <&4
verify_artifact_paths
published=true
echo "Created verified DMG: $OUTPUT_DIR/$DMG_FILENAME"
