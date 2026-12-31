#!/bin/bash
set -euo pipefail

case ${BASH_SOURCE[0]} in
    /*) script_path=${BASH_SOURCE[0]} ;;
    *) script_path=./${BASH_SOURCE[0]} ;;
esac
CDPATH= cd -- "${script_path%/*}/"
source_dir=$PWD
command -v jq >/dev/null || { echo 'jq is required for the CI workflow tests.' >&2; exit 1; }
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

extract_ci_step() {
    awk -v name="$1" '
        $0 == "      - name: " name { step=1; next }
        step && /^        run: \|$/ { body=1; next }
        body && /^          / { print substr($0, 11); next }
        body && /^$/ { print; next }
        body { exit }
    ' "$source_dir/.github/workflows/ci.yml" > "$2"
    [[ -s $2 ]] || { printf 'CI workflow shell step missing: %s\n' "$1" >&2; exit 1; }
}
docs_step=$tmp/docs-step.sh
cancel_step=$tmp/cancel-step.sh
aggregate_step=$tmp/aggregate-step.sh
extract_ci_step 'Check documentation for each commit' "$docs_step"
extract_ci_step 'Cancel verified predecessor' "$cancel_step"
extract_ci_step 'Require every check' "$aggregate_step"
zeros=0000000000000000000000000000000000000000
event=$tmp/first-push-event.json
check_first_push() {
    EVENT=push BEFORE="$zeros" SHA="$first_push_tip" \
        GITHUB_EVENT_PATH="$event" bash -eo pipefail "$docs_step"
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
    GITHUB_EVENT_PATH="$tmp/missing.json" bash -eo pipefail "$docs_step"
contains 'invalid or incomplete first-push commit list'

expect 0 env EVENT=schedule SHA="$first_push_tip" bash -eo pipefail "$docs_step"
expect 1 env EVENT=schedule SHA="$first_push_commit" bash -eo pipefail "$docs_step"
contains "docs-check: $first_push_commit: missing images"
expect 0 env EVENT=workflow_dispatch SHA="$first_push_tip" bash -eo pipefail "$docs_step"
expect 2 env EVENT=schedule SHA='' bash -eo pipefail "$docs_step"
contains 'missing or invalid event SHA'
expect 1 env EVENT=pull_request PR_BASE="$bad_root" PR_HEAD="$first_push_commit" SHA="$first_push_tip" \
    bash -eo pipefail "$docs_step"
contains "docs-check: $first_push_commit: missing images"
rejects "docs-check: $bad_root:"
expect 2 env EVENT=pull_request PR_BASE="$bad_root" PR_HEAD='' SHA="$first_push_tip" \
    bash -eo pipefail "$docs_step"
contains 'missing or invalid PR_HEAD SHA'
expect 2 env EVENT=push BEFORE='' SHA="$first_push_tip" bash -eo pipefail "$docs_step"
contains 'missing or invalid BEFORE SHA'
expect 2 env EVENT=push FORCED=null BEFORE="$first_push_commit" SHA="$first_push_tip" \
    bash -eo pipefail "$docs_step"
contains 'push ancestry metadata is missing'

# Both production steps use only this API double. The cancellation step runs
# outside any checkout and a write is recorded only for the exact normal POST.
api_fixture=$tmp/api
mkdir -p "$api_fixture/bin" "$tmp/no-checkout"
cat > "$api_fixture/bin/gh" <<'GH'
#!/bin/bash
set -euo pipefail
printf '%s\n' "$*" >> "$API_FIXTURE/calls"
case "$*" in
    'api repos/fixture/repo/actions/workflows/ci.yml/runs?branch=main&event=push&per_page=100&page=1')
        [[ $SCENARIO != lookup-failed ]] || exit 1
        cat "$API_FIXTURE/history"
        ;;
    'api repos/fixture/repo/git/ref/heads/main')
        tip=$SHA
        if [[ ${SCENARIO-} == main-moved && -e $API_FIXTURE/main-read ]]; then tip=$BEFORE; fi
        touch "$API_FIXTURE/main-read"
        jq -n --arg tip "$tip" '{ref:"refs/heads/main",object:{type:"commit",sha:$tip}}'
        ;;
    "api repos/fixture/repo/compare/$BEFORE...$SHA")
        ancestor=$BEFORE
        if [[ ${SCENARIO-} == wrong-ancestor ]]; then ancestor=$SHA; fi
        jq -n --arg before "$BEFORE" --arg ancestor "$ancestor" \
            '{status:"ahead",base_commit:{sha:$before},merge_base_commit:{sha:$ancestor}}'
        ;;
    "api repos/fixture/repo/actions/workflows/ci.yml/runs?branch=main&event=push&head_sha=$BEFORE&per_page=100 --paginate --slurp")
        [[ $SCENARIO != lookup-failed ]] || exit 1
        if [[ ${SCENARIO-} == incomplete ]]; then
            jq -s '[{total_count:2,workflow_runs:.}]' "$API_FIXTURE/candidate"
        elif [[ ${SCENARIO-} == ambiguous ]]; then
            jq '[{total_count:2,workflow_runs:[.,(.id+=2)]}]' "$API_FIXTURE/candidate"
        else
            jq -s '[{total_count:1,workflow_runs:.}]' "$API_FIXTURE/candidate"
        fi
        ;;
    'api repos/fixture/repo/git/matching-refs/tags/?per_page=100 --paginate --slurp')
        case "${SCENARIO-}" in
            tagged) jq -n --arg sha "$BEFORE" '[[{ref:"refs/tags/v1",object:{type:"commit",sha:$sha}}]]' ;;
            annotated-tag|unrelated-tag|tag-failed) jq -n --arg sha "$SHA" '[[{ref:"refs/tags/v1",object:{type:"tag",sha:$sha}}]]' ;;
            *) printf '[[]]\n' ;;
        esac
        ;;
    "api repos/fixture/repo/git/tags/$SHA")
        [[ $SCENARIO != tag-failed ]] || exit 1
        target=$BEFORE
        if [[ $SCENARIO == unrelated-tag ]]; then target=$SHA; fi
        jq -n --arg sha "$target" '{object:{type:"commit",sha:$sha}}'
        ;;
    'api repos/fixture/repo/actions/workflows/release.yml/runs?per_page=100 --paginate --slurp')
        case "${SCENARIO-}" in
            release-active) printf '[{"total_count":1,"workflow_runs":[{"id":99,"status":"waiting"}]}]\n' ;;
            release-failed) exit 1 ;;
            *) printf '[{"total_count":0,"workflow_runs":[]}]\n' ;;
        esac
        ;;
    'api repos/fixture/repo/actions/runs/41')
        case "${SCENARIO-}" in
            race-completed) jq '.status="completed" | .conclusion="success"' "$API_FIXTURE/candidate" ;;
            race-attempt) jq '.run_attempt=2' "$API_FIXTURE/candidate" ;;
            *) cat "$API_FIXTURE/candidate" ;;
        esac
        ;;
    'api --method POST --include repos/fixture/repo/actions/runs/41/cancel')
        printf 'POST\n' >> "$API_FIXTURE/writes"
        case "${SCENARIO-}" in
            race-conflict) printf 'HTTP/2 409 Conflict\n'; exit 1 ;;
            post-failed) printf 'HTTP/2 500 Internal Server Error\n'; exit 1 ;;
            *) printf 'HTTP/2 202 Accepted\n' ;;
        esac
        ;;
    *) printf 'Unexpected gh invocation: %s\n' "$*" >&2; exit 97 ;;
esac
GH
chmod +x "$api_fixture/bin/gh"

candidate() {
    jq -n --arg sha "$1" '{
        id:41, path:".github/workflows/ci.yml", event:"push", head_branch:"main", head_sha:$sha,
        repository:{id:3}, head_repository:{id:3}, run_number:4, run_attempt:1,
        status:"in_progress", conclusion:null
    }'
}
docs_push() {
    : > "$tmp/route-output"
    env PATH="$api_fixture/bin:$PATH" API_FIXTURE="$api_fixture" SCENARIO="${3-}" \
        REPO=fixture/repo REPO_ID=3 RUN_NUMBER=5 EVENT=push FORCED="${4:-false}" GITHUB_OUTPUT="$tmp/route-output" \
        BEFORE="$1" SHA="$2" bash -eo pipefail "$docs_step"
}

# A valid implementation push starts after a successful pre-policy run. Do
# not recheck that run's old undocumented commit or require a validation ZIP.
candidate "$bad_root" | jq '{workflow_runs:[(.run_number=3 | .status="completed" | .conclusion="success")]}' > "$api_fixture/history"
git read-tree "$bad_root"
put docs/DEVELOPMENT.md 'Introduce the CI policy'
first_policy_tip=$(make_commit 'Introduce the CI policy' -p "$bad_root")
git update-ref HEAD "$first_policy_tip"
expect 0 docs_push "$bad_root" "$first_policy_tip"
rejects "docs-check: $bad_root:"
[[ ! -s $tmp/route-output ]] || exit 1

# An active predecessor is only a hint to start the isolated cancellation job.
candidate "$first_policy_tip" > "$api_fixture/candidate"
git read-tree "$first_policy_tip"
put docs/DEVELOPMENT.md 'Subsequent change'
next_tip=$(make_commit 'Another documented change' -p "$first_policy_tip")
git update-ref HEAD "$next_tip"
cp "$api_fixture/history" "$tmp/success-only"
for mutation in '.' '.status="queued"' '.status="completed"|.conclusion="failure"' \
                '.status="completed"|.conclusion="cancelled"' '.run_attempt=2' '.head_repository.id=9' \
                '.head_sha="other"' '.run_number=5' '.event="workflow_dispatch"' '.head_branch="other"' \
                '.path=".github/workflows/release.yml"'; do
    jq "$mutation" "$api_fixture/candidate" | jq -s '.[1].workflow_runs += [.[0]] | .[1]' - "$tmp/success-only" > "$api_fixture/history"
    expect 0 docs_push "$first_policy_tip" "$next_tip"
    case $mutation in
        '.'|'.status="queued"') expected=cancel_candidate=true ;;
        *) expected='' ;;
    esac
    [[ $(<"$tmp/route-output") == "$expected" ]] || { echo "Wrong cancellation routing: $mutation" >&2; exit 1; }
done
mv "$tmp/success-only" "$api_fixture/history"

# The last success predates BEFORE: an uncovered, potentially cancelled,
# intervening commit must still fail, even though the tip alone passes.
git update-ref HEAD "$first_push_tip"
expect 1 docs_push "$first_push_commit" "$first_push_tip"
contains "docs-check: $first_push_commit: missing images"
rejects "docs-check: $bad_root:"
expect 1 docs_push "$first_policy_tip" "$first_push_tip" '' true
contains "docs-check: $first_push_commit: missing images"
rejects "docs-check: $bad_root:"
expect 2 docs_push "$root" "$first_push_tip" '' true
contains 'cannot establish a base for both documentation ranges'
expect 2 docs_push "$root" "$first_push_tip"
contains 'push base is not an ancestor'
expect 2 docs_push "$bad_root" "$first_push_commit"
contains 'checkout does not match the push tip'
expect 2 docs_push "$first_push_commit" "$first_push_tip" lookup-failed
contains 'cannot establish the last documented main ancestor'
jq '.workflow_runs[0].head_repository.id=9' "$api_fixture/history" > "$tmp/wrong-history"
mv "$tmp/wrong-history" "$api_fixture/history"
expect 2 docs_push "$first_push_commit" "$first_push_tip"
contains 'cannot establish the last documented main ancestor'

cancel_push() (
    cd "$tmp/no-checkout"
    rm -f "$api_fixture/main-read" "$api_fixture/writes" "$api_fixture/calls" "$tmp/summary"
    env PATH="$api_fixture/bin:$PATH" API_FIXTURE="$api_fixture" SCENARIO="${1-}" \
        GITHUB_STEP_SUMMARY="$tmp/summary" REPO=fixture/repo REPO_ID=3 RUN_ID=42 RUN_NUMBER=5 ATTEMPT="${ATTEMPT:-1}" \
        FORCED="${FORCED:-false}" CREATED="${CREATED:-false}" DELETED="${DELETED:-false}" \
        BEFORE="${BEFORE_OVERRIDE:-$first_push_commit}" SHA="$first_push_tip" \
        bash -eo pipefail "$cancel_step"
)
assert_no_cancel() {
    [[ ! -e $api_fixture/writes ]] || { echo 'Unexpected cancellation request' >&2; cat "$out" >&2; exit 1; }
}
candidate "$first_push_commit" > "$api_fixture/candidate"
expect 0 cancel_push
contains 'cancellation requested for run 41'
[[ $(<"$api_fixture/writes") == POST ]]
[[ $(<"$tmp/summary") == 'Superseded main push: cancellation requested for run 41.' ]]
expect 0 cancel_push unrelated-tag
contains 'cancellation requested for run 41'
[[ $(<"$api_fixture/writes") == POST ]]
for flag in ATTEMPT=2 FORCED=true CREATED=true DELETED=true "BEFORE_OVERRIDE=$zeros"; do
    export "${flag?}"
    expect 0 cancel_push
    contains 'no cancellation'
    [[ ! -e $api_fixture/calls ]]
    unset "${flag%%=*}"
done
for scenario in wrong-ancestor lookup-failed incomplete ambiguous tagged annotated-tag tag-failed \
                release-active release-failed main-moved race-completed race-attempt; do
    expect 0 cancel_push "$scenario"
    contains 'no cancellation'
    assert_no_cancel
done
for mutation in '.head_branch="other"' '.head_repository.id=9' '.repository.id=9' \
                '.path=".github/workflows/other.yml"' '.event="workflow_dispatch"' \
                '.head_sha="wrong"' '.run_number=5' '.run_attempt=2' '.id=42' '.status="completed"'; do
    candidate "$first_push_commit" | jq "$mutation" > "$api_fixture/candidate"
    expect 0 cancel_push
    contains 'no unique active predecessor'
    assert_no_cancel
done
candidate "$first_push_commit" > "$api_fixture/candidate"
expect 0 cancel_push race-conflict
contains 'predecessor changed before cancellation'
[[ $(<"$api_fixture/writes") == POST ]]
expect 1 cancel_push post-failed
contains 'cancellation request failed'
[[ $(<"$tmp/summary") == 'Superseded main push: cancellation request failed for run 41.' ]]
[[ $(<"$api_fixture/writes") == POST ]]

export CHECK_EVENT=push
results='{"documentation":{"result":"success"},"version":{"result":"success"},"validation":{"result":"success","outputs":{"coverage":"full"}}}'
expect 0 env CHECK_EVENT=schedule RESULTS="$(jq '.version.result="skipped"' <<< "$results")" bash -eo pipefail "$aggregate_step"
expect 0 env RESULTS="$results" bash -eo pipefail "$aggregate_step"
expect 0 env RESULTS="$(jq '.validation.outputs.coverage="partial"' <<< "$results")" bash -eo pipefail "$aggregate_step"
for mutation in '.documentation.result="skipped"' '.validation.result="cancelled"' \
                'del(.validation.outputs.coverage)' '.validation.outputs.coverage="FULL"' \
                'del(.documentation)' '.other={result:"success"}' '.version.result="failure"' '.version.result="skipped"'; do
    expect 1 env RESULTS="$(jq "$mutation" <<< "$results")" bash -eo pipefail "$aggregate_step"
done

compact='{"documentation":{"result":"success","outputs":{"compact":"version","plan":"nonempty","image":"same"}},"version":{"result":"success","outputs":{"image":"same","report":"version-result"}},"validation":{"result":"skipped"}}'
expect 0 env RESULTS="$compact" bash -eo pipefail "$aggregate_step"
expect 0 env RESULTS="$(jq '.documentation.outputs.compact="docs"|.version.outputs={}' <<< "$compact")" bash -eo pipefail "$aggregate_step"
expect 0 env RESULTS="$(jq '.version.outputs.image="changed"|.validation={result:"success",outputs:{coverage:"full"}}' <<< "$compact")" bash -eo pipefail "$aggregate_step"
for mutation in '.documentation.result="failure"' '.validation.result="cancelled"' \
                '.documentation.outputs.compact="other"' 'del(.documentation.outputs.plan)' \
                '.validation.result="success"' '.documentation.outputs.plan=""' '.version.result="skipped"' \
                'del(.version.outputs.report)' '.version.outputs.image="changed"' '.version.result="failure"' \
                '.version.outputs.image="changed"|.validation={result:"success",outputs:{coverage:"partial"}}'; do
    expect 1 env RESULTS="$(jq "$mutation" <<< "$compact")" bash -eo pipefail "$aggregate_step"
done

unset CHECK_EVENT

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
