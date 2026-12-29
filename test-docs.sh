#!/bin/bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"
source_dir=$PWD
command -v jq >/dev/null || { echo 'jq is required for the first-push documentation tests.' >&2; exit 1; }
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
for name in $(git rev-parse --local-env-vars); do unset "$name"; done
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export GIT_AUTHOR_NAME=Fixture GIT_AUTHOR_EMAIL=fixture@example.com
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
mkdir "$tmp/repo"
cd "$tmp/repo"
export LC_ALL=C
GIT_TEMPLATE_DIR= git init -q
out=$tmp/out
msg=$tmp/message
cases=0
expect() {
    local status=$1 got=0
    shift
    "$@" >"$out" 2>&1 || got=$?
    if [[ $got != "$status" ]]; then
        printf 'Expected exit %s, got %s: %s\n' "$status" "$got" "$*" >&2
        cat "$out" >&2
        exit 1
    fi
    cases=$((cases + 1))
}
contains() { grep -Fq -- "$1" "$out" || { printf 'Missing: %s\n' "$1" >&2; cat "$out" >&2; exit 1; }; }
rejects() { if grep -Fq -- "$1" "$out"; then cat "$out" >&2; exit 1; fi; }
put() {
    local oid
    oid=$(printf '%s' "$2" | git hash-object -w --stdin)
    git update-index --add --cacheinfo "${3:-100644},$oid,$1"
}
remove() { git update-index --force-remove -- "$1"; }
make_commit() { printf '%s\n' "$1" | git commit-tree "$(git write-tree)" "${@:2}"; }
message() { printf '%s\n' "$@" >"$msg"; }

# Fail first on the missing decision, not on a missing executable or hook.
banner=Sources/DoorayBoardUI/BannerCardView.swift
expected=$'readme\tREADME.md\nusage\tdocs/USAGE.md\ndevelopment\tdocs/DEVELOPMENT.md\nimages\tdocs/images/banner-*.png'
actual=
if [[ -x $source_dir/check-docs.sh ]]; then
    cp "$source_dir/check-docs.sh" .
    actual=$(./check-docs.sh --plan "$banner")
fi
[[ $actual == "$expected" ]] || { printf 'Banner plan mismatch. Expected:\n%s\nActual:\n%s\n' "$expected" "$actual" >&2; exit 1; }
cases=$((cases + 1))

expect 0 ./check-docs.sh --plan launchagent-common.sh
contains $'usage\tdocs/USAGE.md'
contains $'development\tdocs/DEVELOPMENT.md'
expect 0 ./check-docs.sh --plan lifecycle-paths.sh
contains $'usage\tdocs/USAGE.md'
contains $'development\tdocs/DEVELOPMENT.md'
rejects $'readme\t'
rejects $'architecture\t'
rejects $'glossary\t'
rejects $'images\t'
expect 0 ./check-docs.sh --plan .github/workflows/validation.yml
contains $'development\tdocs/DEVELOPMENT.md'
expect 0 ./check-docs.sh --plan test-lifecycle.sh
contains $'development\tdocs/DEVELOPMENT.md'
rejects $'usage\t'

expect 2 ./check-docs.sh --plan
expect 2 ./check-docs.sh --bogus
expect 2 ./check-docs.sh --commit --help
expect 2 ./check-docs.sh --commit missing
expect 2 ./check-docs.sh --range missing HEAD
expect 0 ./check-docs.sh --plan "Sources/DoorayBoardAdapters/Receive 한국어.swift" Sources/DoorayBoardCore/DomainModels.swift
for key in $'usage\tdocs/USAGE.md' $'architecture\tdocs/ARCHITECTURE.md' $'development\tdocs/DEVELOPMENT.md' $'glossary\tGLOSSARY.md'; do contains "$key"; done
expect 0 ./check-docs.sh --plan "$banner" Sources/DoorayBoardUI/BoardCardView.swift
contains 'docs/images/banner-*.png'
contains 'docs/images/board-*.png'
expect 0 ./check-docs.sh --plan Sources/New/Nested.swift
contains $'architecture\tdocs/ARCHITECTURE.md'
contains $'development\tdocs/DEVELOPMENT.md'

mkdir .githooks .git/hooks
cp "$source_dir/.githooks/commit-msg" .githooks/
printf 'unrelated hook\n' > .git/hooks/pre-push
ln -s "$source_dir/.githooks/commit-msg" .git/hooks/commit-msg
expect 2 ./check-docs.sh --install
[[ -L .git/hooks/commit-msg ]]
rm .git/hooks/commit-msg
printf 'existing hook\n' > .git/hooks/commit-msg
expect 2 ./check-docs.sh --install
[[ $(<.git/hooks/commit-msg) == 'existing hook' ]]
cp .githooks/commit-msg .git/hooks/commit-msg
chmod -x .git/hooks/commit-msg
expect 2 ./check-docs.sh --install
rm .git/hooks/commit-msg
expect 2 env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=custom ./check-docs.sh --install
expect 2 env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=hook.fixture.event GIT_CONFIG_VALUE_0=commit-msg ./check-docs.sh --install
expect 2 env GIT_CONFIG_COUNT=1 'GIT_CONFIG_KEY_0=hook.code review.event' GIT_CONFIG_VALUE_0=commit-msg ./check-docs.sh --install
expect 0 ./check-docs.sh --install
expect 0 ./check-docs.sh --install
[[ $(<.git/hooks/pre-push) == 'unrelated hook' ]]
check() { git hook run commit-msg -- "$msg"; }

put "$banner" original
put README.md original
put docs/DEVELOPMENT.md original
put docs/USAGE.md original
put docs/images/banner-mode.png original
root=$(make_commit 'Full initial change')
expect 0 ./check-docs.sh --commit "$root"
message 'Initial change'
expect 0 check
git update-ref HEAD "$root"

put signing-identity.sh changed
message 'Change signer selection'
expect 1 ./check-docs.sh --commit-msg "$msg"
contains 'staged: missing usage (docs/USAGE.md)'
contains 'staged: missing development (docs/DEVELOPMENT.md)'
signing_uncovered=$(make_commit 'Change signer selection' -p "$root")
expect 1 ./check-docs.sh --range "$root" "$signing_uncovered"
contains "$signing_uncovered: missing usage (docs/USAGE.md)"
contains "$signing_uncovered: missing development (docs/DEVELOPMENT.md)"
message $'Factor signer lookup\n\nDocs-Skip: usage,development — Exact identity lookup order and signing commands are unchanged.'
expect 0 ./check-docs.sh --commit-msg "$msg"
git read-tree "$root"

put lifecycle-paths.sh changed
message 'Change shared lifecycle paths'
expect 1 ./check-docs.sh --commit-msg "$msg"
contains 'staged: missing usage (docs/USAGE.md)'
contains 'staged: missing development (docs/DEVELOPMENT.md)'
helper_uncovered=$(make_commit 'Change shared lifecycle paths' -p "$root")
expect 1 ./check-docs.sh --range "$root" "$helper_uncovered"
contains "$helper_uncovered: missing usage (docs/USAGE.md)"
contains "$helper_uncovered: missing development (docs/DEVELOPMENT.md)"

put docs/DEVELOPMENT.md 'Explain the shared lifecycle change'
expect 1 ./check-docs.sh --commit-msg "$msg"
contains 'staged: missing usage (docs/USAGE.md)'
rejects 'staged: missing development'
put docs/USAGE.md 'Explain the lifecycle behavior for users'
expect 0 ./check-docs.sh --commit-msg "$msg"
helper_covered=$(make_commit 'Document the shared lifecycle change' -p "$root")
expect 0 ./check-docs.sh --range "$root" "$helper_covered"

git read-tree "$root"
put test-lifecycle.sh changed
message 'Change the lifecycle test'
expect 1 ./check-docs.sh --commit-msg "$msg"
contains 'staged: missing development (docs/DEVELOPMENT.md)'
rejects 'staged: missing usage'
put docs/DEVELOPMENT.md 'Explain the lifecycle test'
expect 0 ./check-docs.sh --commit-msg "$msg"

git read-tree "$root"
put "$banner" changed
put docs/USAGE.md changed
message 'Partial documentation'
expect 1 check
contains 'docs-check: staged:'
contains 'readme (README.md)'
contains 'development (docs/DEVELOPMENT.md)'
contains 'images (docs/images/banner-*.png)'
rejects 'usage (docs/USAGE.md)'
partial=$(make_commit 'Partial documentation' -p "$root")

printf 'worktree only' > README.md
put docs/images/board-idle.png changed
remove docs/DEVELOPMENT.md
put README.md original 100755
put docs/images/banner-empty.png ''
put docs/images/banner-link.png changed 120000
put 'docs/images/sub/banner-nested.png' changed
expect 1 check
contains 'readme (README.md)'
contains 'development (docs/DEVELOPMENT.md)'
contains 'images (docs/images/banner-*.png)'
put docs/DEVELOPMENT.md ''
expect 1 check
contains 'development (docs/DEVELOPMENT.md)'

reason='The existing instructions still describe the same controls.'
message 'Internal layout' '' "Docs-Skip: readme,development,images — $reason"
expect 0 check
message 'Internal layout' '' "Docs-Skip: readme , development — $reason" 'Docs-Skip: images — The screenshots still match the rendered panels.' 'Signed-off-by: Fixture <fixture@example.com>'
expect 0 check
for keys in 'readme,development' ',readme,development,images' 'readme,development,images,' 'readme,,development,images' 'readme,readme,development,images' 'readme,development,images,new' 'all' '*' 'readme,development,images,usage'; do
    message 'Internal layout' '' "Docs-Skip: $keys — $reason"
    expect 1 check
    contains 'docs-check: staged:'
done
for invalid in '' '   ' TODO N/A -; do
    message 'Internal layout' '' "Docs-Skip: readme,development,images — $invalid"
    expect 1 check
    contains 'Docs-Skip:'
done
message "Docs-Skip: readme,development,images — $reason"
expect 1 check
message 'Internal layout' '' "Docs-Skip: readme,development,images — $reason" 'This paragraph continues the example.'
expect 1 check
message 'Internal layout' '' "# Docs-Skip: readme,development,images — $reason"
expect 1 check
expect 2 ./check-docs.sh --commit-msg "$tmp/missing"

message 'Complete documentation'
put README.md changed
put docs/DEVELOPMENT.md changed
put docs/images/banner-mode.png changed
expect 0 check
full=$(make_commit 'Complete documentation' -p "$root")
GIT_INDEX_FILE=$tmp/alternate git read-tree "$partial"
GIT_INDEX_FILE=$tmp/alternate expect 1 check
contains 'readme (README.md)'
expect 0 check
mv check-docs.sh "$tmp/checker"
expect 2 check
contains 'docs-check:'
mv "$tmp/checker" check-docs.sh

put Sources/DoorayBoardUI/BoardCardView.swift changed
remove docs/images/board-idle.png
expect 1 check
contains 'images (docs/images/board-*.png)'
rejects 'images (docs/images/banner-*.png)'
message 'Board refactor' '' 'Docs-Skip: images — The board still renders the same cards.'
expect 0 check
message 'Both layouts'
put docs/images/board-idle.png changed
expect 0 check

# Rename across policy groups: the removed path is still relevant.
git read-tree "$root"
remove "$banner"
put $'Sources/DoorayBoardAdapters/수신 파일\n이름.swift' original
message 'Move a source'
expect 1 check
for key in readme usage architecture development images; do contains "staged: missing $key ("; done
contains 'docs/images/banner-*.png'

# Unmerged entries are unreadable even when no documentation is required.
git read-tree "$root"
oid=$(printf '%s' conflict | git hash-object -w --stdin)
printf '100644 %s 2\tconflict\n' "$oid" | git update-index --index-info
expect 2 check
contains 'docs-check: staged:'
printf '%s\n' "$root" > .git/MERGE_HEAD
expect 0 check
rm .git/MERGE_HEAD

git read-tree "$root"
expect 0 check
put Tests/Fixture.swift test
expect 0 check
message 'Test change' '' "Docs-Skip: usage — $reason"
expect 1 check
contains 'only missing keys'
message 'Test change'
git read-tree "$partial"
put README.md later
put docs/DEVELOPMENT.md later
put docs/images/banner-mode.png later
expect 0 check
later=$(make_commit 'Docs only' -p "$partial")
expect 1 ./check-docs.sh --range "$root" "$later"
contains "docs-check: $partial: missing images"
rejects "docs-check: $later:"
expect 0 ./check-docs.sh --commit "$later"
expect 0 ./check-docs.sh --range "$root" "$full"
more=$(make_commit 'A second valid commit' -p "$full")
expect 0 ./check-docs.sh --range "$root" "$more"
expect 0 ./check-docs.sh --range "$full" "$full"
merge=$(make_commit 'Merge with a different tree' -p "$full" -p "$more")
expect 0 ./check-docs.sh --commit "$merge"
expect 0 ./check-docs.sh --range "$root" "$merge"
# A distinct tree is needed to make the second commit require documentation.
git read-tree "$partial"
put "$banner" changed-again
uncovered=$(make_commit 'Another uncovered change' -p "$partial")
expect 1 ./check-docs.sh --range "$root" "$uncovered"
contains "docs-check: $partial: missing images"
contains "docs-check: $uncovered: missing images"

git read-tree --empty
put "$banner" uncovered
bad_root=$(make_commit 'Uncovered initial change')
expect 1 ./check-docs.sh --commit "$bad_root"
contains "docs-check: $bad_root: missing images"

# A new main ref publishes two local commits over history predating the policy.
git read-tree "$bad_root"
put "$banner" first-push-change
first_push_commit=$(make_commit 'Undocumented first push change' -p "$bad_root")
put docs/USAGE.md first-push-docs
first_push_tip=$(make_commit 'Docs-only first push tip' -p "$first_push_commit")
git update-ref HEAD "$first_push_tip"
expect 0 ./check-docs.sh --commit "$first_push_tip"
expect 1 ./check-docs.sh --range "$bad_root" "$first_push_tip"
contains "docs-check: $first_push_commit: missing images"
rejects "docs-check: $bad_root:"

first_push_step=$tmp/first-push.sh
awk '
    /^      - name: Check documentation for each commit$/ { step=1; next }
    step && /^        run: \|$/ { body=1; next }
    body && /^          / { print substr($0, 11); next }
    body && /^$/ { print; next }
    body { exit }
' "$source_dir/.github/workflows/ci.yml" > "$first_push_step"
[[ -s $first_push_step ]] || { echo 'Documentation check workflow shell step missing' >&2; exit 1; }
zeros=0000000000000000000000000000000000000000
event=$tmp/first-push-event.json
check_first_push() {
    EVENT=push BEFORE="$zeros" SHA="$first_push_tip" \
        GITHUB_EVENT_PATH="$event" bash -eo pipefail "$first_push_step"
}
write_push_event() {
    printf '{"ref":"%s","created":true,"before":"%s","after":"%s","commits":%s%s}\n' \
        "$1" "$zeros" "$2" "$3" "${4-}" > "$event"
}
write_push_event refs/heads/main "$first_push_tip" \
    "[{\"id\":\"$first_push_commit\"},{\"id\":\"$first_push_tip\"}]"
expect 1 check_first_push
contains "docs-check: $first_push_commit: missing images"
rejects "docs-check: $bad_root:"
rejects "docs-check: $first_push_tip:"

tip_only="[{\"id\":\"$first_push_tip\"}]"
write_push_event refs/heads/main "$first_push_tip" "$tip_only"
expect 0 check_first_push
write_push_event refs/heads/main "$first_push_tip" "$tip_only" ',"size":2'
expect 2 check_first_push
contains 'invalid or incomplete first-push commit list'
write_push_event refs/heads/main "$first_push_tip" "[{\"id\":\"$first_push_commit\"}]"
expect 2 check_first_push
contains 'invalid or incomplete first-push commit list'
write_push_event refs/heads/main "$first_push_commit" "$tip_only"
expect 2 check_first_push
contains 'invalid or incomplete first-push commit list'
write_push_event refs/heads/other "$first_push_tip" "$tip_only"
expect 2 check_first_push
contains 'invalid or incomplete first-push commit list'
write_push_event refs/heads/main "$first_push_tip" \
    "[{\"id\":\"$root\"},{\"id\":\"$first_push_tip\"}]"
expect 2 check_first_push
contains 'first-push commit is not in the pushed history'

# At the webhook list limit there is no proof that the array is complete.
limited_list=$(awk -v tip="$first_push_tip" 'BEGIN {
    printf "[{\"id\":\"%s\"}", tip
    for (i=1; i<2048; i++) printf ",{\"id\":\"%040d\"}", i
    print "]"
}')
write_push_event refs/heads/main "$first_push_tip" "$limited_list"
expect 2 check_first_push
contains 'invalid or incomplete first-push commit list'
write_push_event refs/heads/main "$first_push_tip" "$tip_only"
expect 2 env EVENT=push BEFORE="$zeros" SHA="$first_push_tip" \
    GITHUB_EVENT_PATH="$tmp/missing.json" bash -eo pipefail "$first_push_step"
contains 'invalid or incomplete first-push commit list'

mkdir "$tmp/amend"
cd "$tmp/amend"
GIT_TEMPLATE_DIR= git init -q
git config core.hooksPath "$source_dir/.githooks"
cp "$source_dir/check-docs.sh" .
amend_seed=$(make_commit 'Amend fixture base')
git update-ref HEAD "$amend_seed"
put "$banner" changed
trailer="Docs-Skip: readme,usage,development,images — $reason"
amend_message=$'Internal layout\n\n'"$trailer"
expect 0 git commit -qm "$amend_message"
amend_head=$(git rev-parse HEAD)
amend_message=$'Clarify the layout change\n\n'"$trailer"
expect 1 git commit --allow-empty -qm "$amend_message"
contains 'only missing keys'
put README.md 'docs-only change'
expect 1 git commit -qm "$amend_message"
contains 'only missing keys'
remove README.md
expect 0 env DOORAY_BOARD_DOCS_AMEND_HEAD="$amend_head" git commit --amend -qm "$amend_message"
[[ $(git rev-parse HEAD^) == "$amend_seed" ]]
expect 0 ./check-docs.sh --commit HEAD

amend_head=$(git rev-parse HEAD)
expect 2 ./check-docs.sh --amend "$amend_seed" --no-edit
contains 'amend target must be the full object ID of current HEAD'
expect 2 ./check-docs.sh --amend HEAD --no-edit
contains 'amend target must be the full object ID of current HEAD'
expect 2 ./check-docs.sh --amend "$amend_head" --no-amend
expect 1 env DOORAY_BOARD_DOCS_AMEND_HEAD="$amend_seed" git commit --amend --no-edit
contains 'amend target must be the full object ID of current HEAD'
[[ $(git rev-parse HEAD) == "$amend_head" ]]

put Sources/DoorayBoardAdapters/Fixture.swift changed
expect 1 ./check-docs.sh --amend "$amend_head" --no-edit
contains 'missing architecture (docs/ARCHITECTURE.md)'
[[ $(git rev-parse HEAD) == "$amend_head" ]]
put docs/ARCHITECTURE.md updated
expect 0 ./check-docs.sh --amend "$amend_head" --no-edit
expect 0 ./check-docs.sh --range "$amend_seed" HEAD
amend_head=$(git rev-parse HEAD)
printf '%s\n' "$amend_head" > .git/shallow
expect 2 ./check-docs.sh --amend "$amend_head" --no-edit
contains 'full Git history is required'
[[ $(git rev-parse HEAD) == "$amend_head" ]]
rm .git/shallow

git read-tree --empty
put "$banner" first-change
amend_root=$(make_commit "$amend_message")
git update-ref HEAD "$amend_root"
expect 1 ./check-docs.sh --amend "$amend_root" -m 'Root replacement without coverage'
contains 'missing images (docs/images/banner-*.png)'
expect 0 ./check-docs.sh --amend "$amend_root" -m $'Clarify the initial layout\n\n'"$trailer"
expect 0 ./check-docs.sh --commit HEAD
[[ $(git rev-parse HEAD) != "$amend_root" && $(git rev-list --count HEAD) == 1 ]]

amend_merge=$(make_commit 'Merge fixture' -p "$amend_root" -p "$amend_head")
git update-ref HEAD "$amend_merge"
expect 2 ./check-docs.sh --amend "$amend_merge" --no-edit
contains 'merge commits require manual documentation review'
expect 0 ./check-docs.sh --commit HEAD

missing_parent=$(printf 'fixture object not written' | git hash-object --stdin)
broken_head=$(
    printf 'tree %s\nparent %s\nauthor Fixture <fixture@example.com> 0 +0000\ncommitter Fixture <fixture@example.com> 0 +0000\n\nMissing parent fixture\n' \
        "$(git write-tree)" "$missing_parent" | git hash-object -w -t commit --stdin
)
git update-ref HEAD "$broken_head"
expect 2 ./check-docs.sh --amend "$broken_head" --no-edit
contains 'cannot read amend target parents'
[[ $(git rev-parse HEAD) == "$broken_head" ]]

cd "$tmp/repo"
printf '%s\n' "$full" > .git/shallow
expect 2 ./check-docs.sh --range "$root" "$full"
contains 'full Git history is required'
expect 2 ./check-docs.sh --commit "$full"
contains 'full Git history is required'
printf 'docs policy: %d cases passed\n' "$cases"
