#!/usr/bin/env bash
set -euo pipefail

if [[ "${EUID:-$(id -u)}" -eq 0 ]]; then
    echo "Error: Do not run bump-version.sh with sudo; run as your normal macOS user." >&2
    exit 1
fi

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"

DOMAIN_MODELS="Sources/DoorayBoardCore/DomainModels.swift"
README_FILE="README.md"
AGENTS_FILE="AGENTS.md"
PARITY_FILE="docs/PARITY_MATRIX.md"
USAGE_FILE="docs/USAGE.md"
BUILD_SCRIPT="build.sh"

usage() {
    cat <<'EOF'
Usage:
  ./bump-version.sh <X.Y.Z|vX.Y.Z>   Update appVersion, README release badge, and versioned docs
  ./bump-version.sh --check          Verify README badge, docs, and build.sh match DomainModels.appVersion
  ./bump-version.sh --check-tag TAG  Verify --check and ensure TAG equals v<appVersion>
  ./bump-version.sh -h | --help      Show this help
EOF
}

read_app_version() {
    awk -F'"' '/appVersion[[:space:]]*=/{print $2; exit}' "$DOMAIN_MODELS"
}

is_release_version() {
    local LC_ALL=C
    local -a components
    local component max=9223372036854775807
    [[ "$1" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$ ]] || return 1
    IFS=. read -r -a components <<< "$1"
    # Compare decimal strings to avoid overflowing Bash arithmetic.
    for component in "${components[@]}"; do
        if (( ${#component} > ${#max} )) ||
           { (( ${#component} == ${#max} )) && [[ "$component" > "$max" ]]; }; then
            return 1
        fi
    done
}

check_sync() {
    local app_version
    app_version="$(read_app_version)"
    if ! is_release_version "$app_version"; then
        echo "FAIL: Invalid or missing appVersion '$app_version' in $DOMAIN_MODELS" >&2
        return 1
    fi

    local errors=0

    if ! grep -Fq "img.shields.io/badge/Release-v${app_version}-blue" "$README_FILE"; then
        echo "FAIL: $README_FILE release badge is out of sync with v${app_version}" >&2
        errors=1
    fi
    if ! grep -Fq "(\`LSUIElement = true\`, \`v${app_version}\`)" "$AGENTS_FILE"; then
        echo "FAIL: $AGENTS_FILE overview version is out of sync with v${app_version}" >&2
        errors=1
    fi
    if ! grep -Fq "(\`v${app_version}\`, 전 타깃 Swift 6 엄격 동시성)" "$PARITY_FILE"; then
        echo "FAIL: $PARITY_FILE suite header version is out of sync with v${app_version}" >&2
        errors=1
    fi
    if ! grep -Fq "macOS 알림 보드 v${app_version} 릴리즈 체크리스트" "$USAGE_FILE"; then
        echo "FAIL: $USAGE_FILE CLI example version is out of sync with v${app_version}" >&2
        errors=1
    fi
    if ! grep -Fq 'appVersion' "$BUILD_SCRIPT" \
        || ! grep -Fq '<string>${VERSION}</string>' "$BUILD_SCRIPT" \
        || grep -Eq '<string>[0-9]+\.[0-9]+\.[0-9]+</string>' "$BUILD_SCRIPT"; then
        echo "FAIL: $BUILD_SCRIPT must parse appVersion dynamically and use \${VERSION} in Info.plist" >&2
        errors=1
    fi

    if [[ "$errors" -ne 0 ]]; then
        echo "Run: ./bump-version.sh ${app_version}" >&2
        return 1
    fi

    echo "Version metadata synced at v${app_version}."
}

check_tag() {
    local tag="${1:-}"
    if [[ -z "$tag" ]]; then
        echo "FAIL: Release tag must not be empty" >&2
        return 1
    fi
    check_sync
    local app_version
    app_version="$(read_app_version)"
    local expected_tag="v${app_version}"
    if [[ "$tag" != "$expected_tag" ]]; then
        echo "FAIL: Release tag '$tag' does not match AppConstants.appVersion '$expected_tag' (bump first via ./bump-version.sh ${tag#v})" >&2
        return 1
    fi
    echo "Release tag '$tag' matches AppConstants.appVersion ($app_version)."
}

apply_bump() {
    local raw_version="$1"
    local new_version="${raw_version#v}"
    if ! is_release_version "$new_version"; then
        echo "Error: Invalid SemVer '$raw_version' (expected X.Y.Z or vX.Y.Z without leading zeros; each component must fit Int64)" >&2
        exit 2
    fi

    sed -i '' -E \
        "s/(appVersion[[:space:]]*=[[:space:]]*\")[0-9]+\.[0-9]+\.[0-9]+(\")/\1${new_version}\2/" \
        "$DOMAIN_MODELS"
    sed -i '' -E \
        "s|(img\\.shields\\.io/badge/Release-v)[0-9]+\\.[0-9]+\\.[0-9]+(-blue)|\\1${new_version}\\2|" \
        "$README_FILE"
    sed -i '' -E \
        "s|(\\(\`LSUIElement = true\`, \`v)[0-9]+\\.[0-9]+\\.[0-9]+(\`\\))|\\1${new_version}\\2|" \
        "$AGENTS_FILE"
    sed -i '' -E \
        "s|(\\(\`v)[0-9]+\\.[0-9]+\\.[0-9]+(\`, 전 타깃 Swift 6 엄격 동시성\\))|\\1${new_version}\\2|" \
        "$PARITY_FILE"
    sed -i '' -E \
        "s|(macOS 알림 보드 v)[0-9]+\\.[0-9]+\\.[0-9]+( 릴리즈 체크리스트)|\\1${new_version}\\2|" \
        "$USAGE_FILE"

    check_sync

    cat <<EOF

Next release steps for v${new_version}:
  1. ./test.sh
  2. (Optional, if UI changed) swift run DoorayBoardScreenshots --output docs/images
  3. Review ./check-docs.sh --plan "$DOMAIN_MODELS" and stage the version changes with affected docs.
  4. Commit as "chore(release): bump to v${new_version}". For unchanged targets only,
     explain each omission in Docs-Skip trailers (see docs/DEVELOPMENT.md).
  5. ./check-docs.sh --commit HEAD && ./bump-version.sh --check-tag v${new_version}
  6. git tag "v${new_version}" && git push origin main "v${new_version}"
EOF
}

if [[ "$#" -lt 1 ]]; then
    usage >&2
    exit 2
fi

case "$1" in
    -h|--help)
        usage
        ;;
    --check)
        if [[ "$#" -ne 1 ]]; then
            usage >&2
            exit 2
        fi
        check_sync
        ;;
    --check-tag)
        if [[ "$#" -ne 2 ]]; then
            usage >&2
            exit 2
        fi
        check_tag "$2"
        ;;
    -*)
        echo "Error: Unknown option '$1'" >&2
        usage >&2
        exit 2
        ;;
    *)
        if [[ "$#" -ne 1 ]]; then
            usage >&2
            exit 2
        fi
        apply_bump "$1"
        ;;
esac
