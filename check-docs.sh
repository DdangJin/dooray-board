#!/bin/bash
set -euo pipefail

keys=(readme usage architecture development glossary images)
context=arguments
tmp=
trap 'if [[ -n $tmp ]]; then rm -rf "$tmp"; fi' EXIT

fatal() { printf 'docs-check: %s: %s\n' "$context" "$1" >&2; exit 2; }
usage() { fatal 'usage: ./check-docs.sh --plan <path>... | --commit-msg <file> | --commit <ref> | --range <base> <head> | --amend <head-oid> [--no-edit | -m <message>] | --install'; }

# Internal image variants are separate obligations but share one trailer key.
target_path() {
    case $1 in
        readme)       printf 'README.md' ;;
        usage)        printf 'docs/USAGE.md' ;;
        architecture) printf 'docs/ARCHITECTURE.md' ;;
        development)  printf 'docs/DEVELOPMENT.md' ;;
        glossary)     printf 'GLOSSARY.md' ;;
        images)       printf 'docs/images/*.png' ;;
        banner)       printf 'docs/images/banner-*.png' ;;
        board)        printf 'docs/images/board-*.png' ;;
    esac
}

collect() {
    case $1 in
        Sources/DoorayBoardUI/*.swift)
            required+=' readme usage development images '
            case ${1#Sources/DoorayBoardUI/} in
                AppSessionCoordinator*.swift|OverlayCoordinator.swift|BoardPresenterContract.swift)
                    required+=' architecture ' ;;
                Banner*.swift) required+=' banner ' ;;
                BoardCardView.swift|DedicatedBoardPanel.swift|BoardHeaderView.swift|BoardStandbyView.swift|BotTickerBarView.swift)
                    required+=' board ' ;;
            esac ;;
        Sources/DoorayBoard/*.swift)
            required+=' readme usage development '
            case ${1#Sources/DoorayBoard/} in
                AppDelegate*.swift|BannerVoiceOverNavigation.swift) required+=' images ' ;;
            esac ;;
        Sources/DoorayBoardCore/*.swift)
            required+=' architecture development '
            case ${1#Sources/DoorayBoardCore/} in
                BoardEngine*.swift|SettingsSchema.swift|ParsingAndClassification.swift|DomainModels.swift|TriageAndSummary.swift|*Policy.swift|BoardWindowGeometry.swift)
                    required+=' usage ' ;;
            esac
            case ${1#Sources/DoorayBoardCore/} in
                DomainModels.swift|BoardEngineContract.swift|SettingsSchema.swift) required+=' glossary ' ;;
            esac ;;
        Sources/DoorayBoardAdapters/*.swift) required+=' architecture development usage ' ;;
        Sources/DoorayBoardScreenshots/*.swift) required+=' images development ' ;;
        Sources/*.swift|Package.swift) required+=' architecture development ' ;;
        build.sh|install-launchagent.sh|launchagent-common.sh|lifecycle-paths.sh|uninstall.sh|setup-signing-cert.sh|signing-identity.sh|package-dmg.sh|bump-version.sh|.github/workflows/release.yml)
            required+=' usage development ' ;;
        test.sh|test-*.sh|.github/workflows/ci.yml|.github/workflows/validation.yml|check-docs.sh|.githooks/commit-msg|ci/*.py)
            required+=' development ' ;;
    esac
}

image_targets() {
    if [[ $required == *' banner '* || $required == *' board '* ]]; then
        [[ $required != *' banner '* ]] || printf 'banner\n'
        [[ $required != *' board '* ]] || printf 'board\n'
    else
        printf 'images\n'
    fi
}

plan() {
    local required='' path key image separator
    for path do
        [[ -n $path && $path != /* && /$path/ != */../* ]] || usage
        collect "${path#./}"
    done
    for key in "${keys[@]}"; do
        [[ $required == *" $key "* ]] || continue
        printf '%s\t' "$key"
        if [[ $key == images ]]; then
            separator=''
            for image in $(image_targets); do
                printf '%s' "$separator"
                target_path "$image"
                separator=', '
            done
        else
            target_path "$key"
        fi
        printf '\n'
    done
}

scan_changes() {
    local header path old_mode new_mode old_oid new_oid status key candidate size
    while IFS= read -r -d '' header; do
        IFS= read -r -d '' path || fatal 'incomplete raw diff'
        IFS=' ' read -r old_mode new_mode old_oid new_oid status <<< "$header"
        [[ $old_mode == :* && -n $status ]] || fatal 'invalid raw diff'
        [[ $status != U ]] || fatal 'unmerged index entries'
        collect "$path"
        [[ $new_mode == 100644 || $new_mode == 100755 ]] || continue
        [[ $old_oid != "$new_oid" ]] || continue
        case $path in
            README.md) candidate=' readme ' ;;
            docs/USAGE.md) candidate=' usage ' ;;
            docs/ARCHITECTURE.md) candidate=' architecture ' ;;
            docs/DEVELOPMENT.md) candidate=' development ' ;;
            GLOSSARY.md) candidate=' glossary ' ;;
            docs/images/*/*) continue ;;
            docs/images/banner-*.png) candidate=' images banner ' ;;
            docs/images/board-*.png) candidate=' images board ' ;;
            docs/images/*.png) candidate=' images ' ;;
            *) continue ;;
        esac
        size=$(git cat-file -s "$new_oid") || fatal 'cannot read changed documentation blob'
        [[ $size == 0 ]] || provided+=$candidate
    done < "$tmp/changes"
}

trim() {
    trimmed=${1#"${1%%[![:space:]]*}"}
    trimmed=${trimmed%"${trimmed##*[![:space:]]}"}
}

parse_skips() {
    local line value reason remaining key trimmed
    git stripspace --strip-comments < "$1" > "$tmp/message" || fatal 'cannot read commit message'
    git -c trailer.separators=: interpret-trailers --parse --no-divider < "$tmp/message" > "$tmp/trailers" || fatal 'cannot parse commit trailers'
    while IFS= read -r line; do
        [[ ${line%%:*} == [Dd][Oo][Cc][Ss]-[Ss][Kk][Ii][Pp] ]] || continue
        trim "${line#*:}"
        value=$trimmed
        if [[ $value != *' — '* ]]; then
            invalid=1
            continue
        fi
        remaining=${value%% — *}
        trim "${value#* — }"
        reason=$trimmed
        case $reason in
            ''|[Tt][Oo][Dd][Oo]|[Nn]/[Aa]|-) invalid=1; continue ;;
        esac
        while :; do
            trim "${remaining%%,*}"
            key=$trimmed
            if [[ $key =~ ^[a-z]+$ && $missing == *" $key "* && $skipped != *" $key "* ]]; then
                skipped+=" $key "
            else
                invalid=1
            fi
            [[ $remaining == *,* ]] || break
            remaining=${remaining#*,}
        done
    done < "$tmp/trailers"
}

check_changes() {
    local required='' provided='' missing='' missing_images='' skipped='' invalid=0 key image
    scan_changes
    for key in "${keys[@]}"; do
        [[ $required == *" $key "* ]] || continue
        if [[ $key == images ]]; then
            for image in $(image_targets); do
                [[ $provided == *" $image "* ]] || missing_images+=" $image"
            done
            [[ -n $missing_images ]] || continue
        else
            [[ $provided != *" $key "* ]] || continue
        fi
        missing+=" $key "
    done
    parse_skips "$1"
    for key in "${keys[@]}"; do
        [[ $missing == *" $key "* && $skipped != *" $key "* ]] || continue
        if [[ $key == images ]]; then
            for image in $missing_images; do
                printf 'docs-check: %s: missing images (%s)\n' "$context" "$(target_path "$image")" >&2
            done
        else
            printf 'docs-check: %s: missing %s (%s)\n' "$context" "$key" "$(target_path "$key")" >&2
        fi
        invalid=1
    done
    if (( invalid )); then
        printf 'docs-check: %s: update the expected paths or use Docs-Skip: key[,key...] — specific reason (only missing keys, each once)\n' "$context" >&2
        return 1
    fi
    return 0
}

resolve() {
    git rev-parse --verify --end-of-options "${1}^{commit}" 2>/dev/null
}

require_full_history() {
    local shallow
    shallow=$(git rev-parse --is-shallow-repository) || fatal 'cannot determine history depth'
    [[ $shallow == false ]] || fatal 'full Git history is required'
}

amend_base() {
    local head parents
    head=$(resolve HEAD) || fatal 'cannot resolve commit at HEAD'
    [[ $1 == "$head" ]] || fatal 'amend target must be the full object ID of current HEAD'
    require_full_history
    parents=$(git rev-list --parents -n 1 "$head" --) || fatal 'cannot read amend target parents'
    case $parents in
        "$head") git hash-object -t tree --stdin </dev/null || fatal 'cannot compute empty tree' ;;
        "$head "*' '*) fatal 'merge commits require manual documentation review' ;;
        "$head "*) printf '%s\n' "${parents#* }" ;;
        *) fatal 'cannot read amend target parents' ;;
    esac
}

amend() {
    local target=$1
    shift
    case $# in
        0) ;;
        1) [[ $1 == --no-edit ]] || usage ;;
        2) [[ $1 == -m ]] || usage ;;
        *) usage ;;
    esac
    context=amend
    amend_base "$target" >/dev/null
    # Git's hook arguments do not distinguish an amend from an ordinary commit.
    DOORAY_BOARD_DOCS_AMEND_HEAD=$target exec git commit --amend "$@"
}

check_commit() {
    local parents
    context=$1
    parents=$(git rev-list --parents -n 1 "$1" --) || fatal 'cannot read parents'
    [[ $parents != *' '*' '* ]] || return 0
    git diff-tree --root --no-commit-id -r --raw --no-abbrev --no-renames -z "$1" -- > "$tmp/changes" || fatal 'cannot read commit diff'
    git log -1 --format=%B "$1" -- > "$tmp/commit-message" || fatal 'cannot read commit message'
    check_changes "$tmp/commit-message"
}

install_hook() {
    local source=.githooks/commit-msg hook dir
    context=install
    if git config --get core.hooksPath >/dev/null; then
        fatal 'core.hooksPath is set; chain the existing hook manually'
    else
        [[ $? == 1 ]] || fatal 'cannot read hook configuration'
    fi
    if git config --get-regexp '^hook\..*\.event$' '^commit-msg$' >/dev/null; then
        fatal 'a commit-msg event is already configured; chain the existing hook manually'
    else
        [[ $? == 1 ]] || fatal 'cannot read configured hook events'
    fi
    hook=$(git rev-parse --git-path hooks/commit-msg) || fatal 'cannot resolve commit-msg hook path'
    [[ -f $source && -x $source ]] || fatal 'run from the repository root with an executable .githooks/commit-msg'
    if [[ -e $hook || -L $hook ]]; then
        [[ ! -L $hook && -f $hook && -x $hook ]] && cmp -s "$source" "$hook" || fatal 'existing commit-msg hook was not changed; chain it manually'
        printf 'docs-check: already installed: %s\n' "$hook"
        return 0
    fi
    dir=${hook%/*}
    mkdir -p "$dir" || fatal 'cannot create hook directory'
    tmp=$(mktemp -d "$dir/.docs-hook.XXXXXXXX") || fatal 'cannot allocate temporary hook'
    cp "$source" "$tmp/commit-msg" && chmod +x "$tmp/commit-msg" || fatal 'cannot prepare hook'
    # Linking into the directory uses the source basename without following an existing hook entry.
    ln "$tmp/commit-msg" "$dir/" || fatal 'cannot install commit-msg hook without overwriting'
    printf 'docs-check: installed: %s\n' "$hook"
}

case ${1-} in
    --plan) (( $# > 1 )) || usage; shift; plan "$@"; exit 0 ;;
    --install) (( $# == 1 )) || usage; install_hook; exit 0 ;;
    --amend) (( $# > 1 )) || usage; shift; amend "$@" ;;
    --commit-msg|--commit) (( $# == 2 )) || usage ;;
    --range) (( $# == 3 )) || usage ;;
    *) usage ;;
esac

tmp=$(mktemp -d) || fatal 'cannot allocate temporary directory'
if [[ $1 == --commit-msg ]]; then
    context=staged
    [[ -r $2 && -f $2 ]] || fatal 'cannot read commit message file'
    base=
    if [[ ${DOORAY_BOARD_DOCS_AMEND_HEAD+set} ]]; then
        context=amend
        base=$(amend_base "$DOORAY_BOARD_DOCS_AMEND_HEAD") || exit $?
    else
        merge_head=$(git rev-parse --git-path MERGE_HEAD) || fatal 'cannot resolve merge state'
        [[ ! -f $merge_head ]] || exit 0
    fi
    git diff --cached --raw --no-abbrev --no-renames -z ${base:+"$base"} -- > "$tmp/changes" || fatal 'cannot read staged diff'
    check_changes "$2"
    exit $?
fi

context=$2
head=$(resolve "$2") || fatal 'cannot resolve commit'
require_full_history
if [[ $1 == --commit ]]; then
    check_commit "$head"
else
    base=$head
    context=$3
    head=$(resolve "$3") || fatal 'cannot resolve range head'
    git rev-list --reverse --no-merges "$base..$head" -- > "$tmp/commits" || fatal 'cannot read commit range'
    result=0
    while IFS= read -r sha; do
        check_commit "$sha" || result=1
    done < "$tmp/commits"
    exit "$result"
fi
