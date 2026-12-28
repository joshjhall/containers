#!/usr/bin/env bash
# Unit tests for bin/publish-github-release.sh (#2076).
#
# A published release can't be changed, so what matters is the order: nothing is
# published until the draft holds everything. gh is replaced by a small fake that
# keeps releases in a JSON file and, like GitHub, refuses to change a published
# one. It also logs each call.
#
# Run via: ./tests/run_unit_tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/framework.sh
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "publish-github-release.sh (#2076)"

# Overridable so a mutation check can point the suite at a scratch copy.
PUBLISH="${PUBLISH:-$PROJECT_ROOT/bin/publish-github-release.sh}"
TAG=v1.2.3
SHA=c0ffee

# _setup RELEASES_JSON: fresh fake GitHub and a full set of release files.
# FAKE_* variables passed to _run switch on failures.
_setup() {
    WORK="$TEST_TEMP_DIR/work"
    command rm -rf "$WORK"
    command mkdir -p "$WORK/bin" "$WORK/dist"
    printf '%s' "$1" >"$WORK/releases.json"
    : >"$WORK/calls"
    printf 'the notes\n' >"$WORK/notes.md"
    printf 'archive\n' >"$WORK/dist/stibbons.tar.gz"
    printf 'sum\n' >"$WORK/dist/stibbons.tar.gz.sha256"
    printf 'sbom\n' >"$WORK/sbom-minimal.json"
    printf 'digests\n' >"$WORK/image-digests.txt"

    command cat >"$WORK/bin/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$WORK/calls"
db="$WORK/releases.json"
save() { command jq "$@" "$db" >"$db.new" && command mv "$db.new" "$db"; }

if [ "$1 $2" = "release upload" ]; then
    # The parent is the script. It handles the signal once this upload ends.
    case "${FAKE_UPLOAD:-ok}" in
        INT | TERM) kill -s "$FAKE_UPLOAD" "$PPID" ;;
    esac
    [ "${FAKE_UPLOAD:-ok}" != fail ] || exit 1
    if [ "${FAKE_UPLOAD:-ok}" = once ] && [ ! -e "$WORK/failed" ]; then
        : >"$WORK/failed"
        exit 1
    fi
    tag="$3"
    shift 3
    [ "$(command jq -r --arg t "$tag" '.[] | select(.tag_name == $t) | .draft' "$db")" = true ] || {
        echo "HTTP 422: immutable release" >&2
        exit 1
    }
    for f in "$@"; do
        [ "$f" != --clobber ] || break
        n="${f##*/}" s="$(command wc -c <"$f")" state=uploaded
        [ "$n" != "${FAKE_DROP:-}" ] || continue
        [ "$n" != "${FAKE_TRUNCATE:-}" ] || s=1
        [ "$n" != "${FAKE_STARTER:-}" ] || state=starter
        save --arg t "$tag" --arg n "$n" --argjson s "$s" --arg st "$state" \
            'map(if .tag_name == $t then .assets = ([.assets[] | select(.name != $n)] + [{name: $n, size: $s, state: $st}]) else . end)'
    done
    exit 0
fi

[ "$1" = api ] || exit 9
shift
method=GET path="" filter=. tag="" name="" body="" draft="" pre="" silent=false paginate=false
while [ $# -gt 0 ]; do
    case "$1" in
        -X) method="$2"; shift ;;
        --jq) filter="$2"; shift ;;
        -f | -F)
            case "$2" in
                tag_name=*) tag="${2#*=}" ;;
                body=@*) body="$(command cat "${2#body=@}")" ;;
                draft=*) draft="${2#*=}" ;;
                name=*) name="${2#*=}" ;;
                prerelease=*) pre="${2#*=}" ;;
            esac
            shift
            ;;
        --silent) silent=true ;;
        --paginate) paginate=true ;;
        *) path="${1%%\?*}" ;;
    esac
    shift
done
[ "$method $path" != "${FAKE_API_FAIL:-}" ] || { echo "HTTP 502" >&2; exit 1; }
id="$(command grep -oE 'releases/[0-9]+' <<<"$path" | command tr -dc 0-9 || true)"
out='{}'
case "$method $path" in
    "GET repos/o/r/releases") out="$(command cat "$db")" ;;
    "GET repos/o/r/commits/refs/tags/v1.2.3")
        [ -z "${FAKE_NO_TAG:-}" ] || exit 1
        sha="$RELEASE_SHA"
        case "${FAKE_TAG_MOVED:-}" in
            before) sha=badc0de ;;
            during) ! command grep -q '^release upload' "$WORK/calls" || sha=badc0de ;;
        esac
        out="{\"sha\": \"$sha\"}"
        ;;
    "GET repos/o/r/releases/"*/assets) out="$(command jq --argjson i "$id" '.[] | select(.id == $i) | .assets' "$db")" ;;
    "GET repos/o/r/releases/"*) out="$(command jq --argjson i "$id" '.[] | select(.id == $i)' "$db")" ;;
    "POST repos/o/r/releases")
        [ -z "${FAKE_LOSE_NOTES:-}" ] || body=""
        save --arg t "$tag" --arg b "$body" --argjson d "${draft:-false}" \
            '. + [{id: 77, tag_name: $t, body: $b, draft: $d, assets: []}]'
        out='{"id": 77}'
        ;;
    "PATCH repos/o/r/releases/"*)
        [ "$(command jq --argjson i "$id" '.[] | select(.id == $i) | .draft' "$db")" = true ] || exit 1
        # GitHub detaches a draft from its tag when an edit omits tag_name.
        save --argjson i "$id" --arg t "${tag:-untagged-$id}" 'map(if .id == $i then .tag_name = $t else . end)'
        [ -z "$body" ] || save --argjson i "$id" --arg b "$body" 'map(if .id == $i then .body = $b else . end)'
        [ -z "$name" ] || save --argjson i "$id" --arg n "$name" 'map(if .id == $i then .name = $n else . end)'
        [ -z "$pre" ] || save --argjson i "$id" --argjson p "$pre" 'map(if .id == $i then .prerelease = $p else . end)'
        [ -z "$draft" ] || [ -n "${FAKE_STAYS_DRAFT:-}" ] || save --argjson i "$id" --argjson d "$draft" 'map(if .id == $i then .draft = $d else . end)'
        out="$(command jq --argjson i "$id" '.[] | select(.id == $i)' "$db")"
        ;;
    "DELETE repos/o/r/releases/"*) save --argjson i "$id" 'map(select(.id != $i))' ;;
    *) exit 9 ;;
esac
# Tiny pages, so a lookup that forgets --paginate misses things.
case "$method $path" in
    "GET repos/o/r/releases" | "GET "*/assets) [ "$paginate" = true ] || out="$(command jq '.[:1]' <<<"$out")" ;;
esac
[ "$silent" = true ] || command jq -r "$filter" <<<"$out"
GH
    printf '#!/bin/sh\necho "$1" >>"$WORK/sleeps"\n' >"$WORK/bin/sleep"
    command chmod +x "$WORK/bin/gh" "$WORK/bin/sleep"
}

# _run [VAR=value...] -- ARGS: run the script in the fake checkout. BASH_ENV is
# cleared because /etc/bash_env would rebuild PATH and drop the fake.
_run() {
    local -a vars=()
    while [ "$1" != "--" ]; do
        vars+=("$1")
        shift
    done
    shift
    RC=0
    OUT="$(cd "$WORK" && /usr/bin/env BASH_ENV='' PATH="$WORK/bin:$PATH" WORK="$WORK" \
        GH_REPO=o/r RELEASE_SHA="$SHA" RELEASE_RETRY_DELAY= ${vars[@]+"${vars[@]}"} /bin/bash "$PUBLISH" "$@" 2>&1)" || RC=$?
}

FILES=(dist/stibbons.tar.gz dist/stibbons.tar.gz.sha256 sbom-minimal.json image-digests.txt)
ALL_NAMES=image-digests.txt,sbom-minimal.json,stibbons.tar.gz,stibbons.tar.gz.sha256
COMPLETE='{"name":"stibbons.tar.gz","size":1,"state":"uploaded"},{"name":"stibbons.tar.gz.sha256","size":1,"state":"uploaded"},{"name":"sbom-minimal.json","size":1,"state":"uploaded"},{"name":"image-digests.txt","size":1,"state":"uploaded"}'

_state() { command jq -r "$1" "$WORK/releases.json"; }
_writes() { command grep -cE -- '-X (POST|PATCH|DELETE)|release upload' "$WORK/calls" || true; }
_assert_not_published() {
    assert_equals 1 "$RC" "$1: the run fails"
    assert_equals 0 "$(_state '[.[] | select(.draft == false)] | length')" "$1: nothing is published"
}

test_fresh_release() {
    _setup '[]'
    _run -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 0 "$RC" "a fresh release succeeds ($OUT)"
    assert_equals "$TAG false" "$(_state '.[] | "\(.tag_name) \(.draft)"')" "one published release for the tag"
    assert_equals "the notes" "$(_state '.[0].body')" "it has the notes"
    assert_equals "$ALL_NAMES" "$(_state '[.[0].assets[].name] | sort_by(.) | join(",")')" "it has every asset"
    assert_contains "$(command grep -- '-X POST' "$WORK/calls")" "draft=true" "it starts as a draft"
    assert_contains "$(command tail -1 "$WORK/calls")" "draft=false" "publishing is the very last call"
    assert_contains "$(command tail -1 "$WORK/calls")" "make_latest=legacy" "a late release doesn't replace a newer one as Latest"
    assert_equals 1 "$(command grep -c 'draft=false' "$WORK/calls")" "it is published once"
}

test_leftover_draft_is_reused() {
    _setup '[{"id":6,"tag_name":"v1.2.30","draft":false,"body":"x","assets":[]},{"id":5,"tag_name":"v1.2.3","name":"wip","prerelease":true,"draft":true,"body":"old","assets":[{"name":"image-digests.txt","size":1,"state":"uploaded"}]}]'
    _run -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 0 "$RC" "a leftover draft is finished ($OUT)"
    assert_equals "5 false the notes" "$(_state '.[] | select(.tag_name == "v1.2.3") | "\(.id) \(.draft) \(.body)"')" \
        "the same draft gets the new notes and is published"
    assert_equals "$TAG $TAG false" "$(_state '.[1] | "\(.tag_name) \(.name) \(.prerelease)"')" "it keeps its tag; title and prerelease flag are reset"
    assert_equals "$ALL_NAMES" "$(_state '[.[1].assets[].name] | sort_by(.) | join(",")')" "it has every asset"
    assert_equals 8 "$(_state '.[1].assets[] | select(.name == "image-digests.txt") | .size')" "its old asset is replaced"

    # Notes that couldn't be updated must not go out with the old ones.
    _setup '[{"id":5,"tag_name":"v1.2.3","draft":true,"body":"old","assets":[]}]'
    _run "FAKE_API_FAIL=PATCH repos/o/r/releases/5" -- "$TAG" notes.md "${FILES[@]}"
    _assert_not_published "a draft that can't be updated"
    assert_equals 0 "$(command grep -c 'release upload' "$WORK/calls" || true)" "nothing is uploaded to it"

    # Published files can't be removed, so an unknown one stops the release.
    _setup '[{"id":5,"tag_name":"v1.2.3","draft":true,"body":"","assets":[{"name":"image-digests.txt","size":1,"state":"uploaded"},{"name":"other.zip","size":1,"state":"uploaded"},{"name":"stray.zip","size":1,"state":"uploaded"}]}]'
    _run -- "$TAG" notes.md "${FILES[@]}"
    _assert_not_published "a draft with an unexpected file"
    assert_contains "$OUT" "stray.zip" "the unexpected file is named"
}

test_failures_publish_nothing() {
    local case
    for case in FAKE_UPLOAD=fail FAKE_DROP=sbom-minimal.json FAKE_TRUNCATE=stibbons.tar.gz \
        FAKE_STARTER=image-digests.txt FAKE_LOSE_NOTES=1 FAKE_NO_TAG=1 FAKE_STAYS_DRAFT=1 \
        "FAKE_API_FAIL=GET repos/o/r/releases" "FAKE_API_FAIL=GET repos/o/r/releases/77" \
        "FAKE_API_FAIL=GET repos/o/r/releases/77/assets" "FAKE_API_FAIL=POST repos/o/r/releases" \
        "FAKE_API_FAIL=PATCH repos/o/r/releases/77" FAKE_TAG_MOVED=before FAKE_TAG_MOVED=during; do
        _setup '[]'
        _run "$case" -- "$TAG" notes.md "${FILES[@]}"
        _assert_not_published "$case"
    done
    _setup '[]'
    _run FAKE_DROP=sbom-minimal.json -- "$TAG" notes.md "${FILES[@]}"
    assert_contains "$OUT" "sbom-minimal.json" "the missing asset is named"
    _setup '[]'
    _run "FAKE_API_FAIL=GET repos/o/r/releases" -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 0 "$(_writes)" "an API error is not taken for 'no release yet'"
}

# The files belong to the commit that was built, so the tag has to as well.
test_moved_tag_is_not_published() {
    _setup '[]'
    _run FAKE_TAG_MOVED=before -- "$TAG" notes.md "${FILES[@]}"
    _assert_not_published "a tag on another commit"
    assert_contains "$OUT" "points at badc0de, but the files were built from $SHA" "both commits are named"
    assert_equals 0 "$(_writes)" "and nothing is created"

    _setup '[]'
    _run FAKE_TAG_MOVED=during -- "$TAG" notes.md "${FILES[@]}"
    _assert_not_published "a tag moved during the upload"
    assert_contains "$OUT" "points at badc0de" "the move is reported"
    assert_equals 1 "$(command grep -c 'release upload' "$WORK/calls")" "it was noticed after uploading"

    _setup '[]'
    _run RELEASE_SHA= -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 1 "$RC" "not knowing the built commit fails"
    assert_contains "$OUT" "RELEASE_SHA is not set" "it says what is missing"
    assert_equals 0 "$(command wc -l <"$WORK/calls" | command tr -d ' ')" "before anything is sent to GitHub"
}

test_failed_run_can_be_repeated() {
    _setup '[]'
    _run FAKE_UPLOAD=fail -- "$TAG" notes.md "${FILES[@]}"
    _assert_not_published "first run"
    assert_equals 3 "$(command grep -c 'release upload' "$WORK/calls")" "it gives up after three attempts"
    assert_equals "10 20" "$(command paste -sd ' ' "$WORK/sleeps")" "and waits longer each time"
    command rm "$WORK/sleeps"
    _run FAKE_UPLOAD=fail RELEASE_RETRY_DELAY=3 -- "$TAG" notes.md "${FILES[@]}"
    assert_equals "3 6" "$(command paste -sd ' ' "$WORK/sleeps")" "the first wait can be set"
    : >"$WORK/calls"
    _run RELEASE_RETRY_DELAY=1.5 -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 1 "$RC" "a wait that can't be doubled is refused"
    assert_contains "$OUT" "must be a whole number of seconds, not '1.5'" "it says why"
    assert_equals 0 "$(command wc -l <"$WORK/calls" | command tr -d ' ')" "before anything is sent to GitHub"
    _run -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 0 "$RC" "the second run finishes the draft ($OUT)"
    assert_equals "1 false" "$(_state '"\(length) \(.[0].draft)"')" "there is one release, published"

    _setup '[]'
    _run FAKE_UPLOAD=once -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 0 "$RC" "one failed upload is retried"
}

test_local_files_are_checked_first() {
    local bad
    : >"$TEST_TEMP_DIR/empty"
    for bad in 'sbom-nomatch-*.json' "$TEST_TEMP_DIR/empty"; do
        _setup '[]'
        _run -- "$TAG" notes.md "${FILES[@]}" "$bad"
        assert_equals 1 "$RC" "a missing or empty asset fails"
        assert_equals 0 "$(command wc -l <"$WORK/calls" | command tr -d ' ')" "before anything is sent to GitHub"
    done
    _setup '[]'
    _run -- "$TAG" nope.md "${FILES[@]}"
    assert_equals 1 "$RC" "missing notes fail"
    _run -- "$TAG" notes.md
    assert_equals 2 "$RC" "no assets is wrong usage"
}

test_published_release() {
    _setup "[{\"id\":5,\"tag_name\":\"v1.2.3\",\"draft\":false,\"body\":\"n\",\"assets\":[$COMPLETE]}]"
    _run -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 0 "$RC" "re-running a finished release succeeds ($OUT)"
    assert_equals 0 "$(_writes)" "and changes nothing"

    _setup "[{\"id\":5,\"tag_name\":\"v1.2.3\",\"draft\":false,\"body\":\"n\",\"assets\":[$COMPLETE,{\"name\":\"stray.zip\",\"size\":1,\"state\":\"uploaded\"}]}]"
    _run -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 1 "$RC" "a published release with an unexpected file fails"
    assert_contains "$OUT" "stray.zip" "it names the file"
    assert_equals 0 "$(_writes)" "and changes nothing"

    # What happened to v4.22.0 to v4.23.4: only binaries, no notes, green run.
    _setup '[{"id":5,"tag_name":"v1.2.3","draft":false,"body":null,"assets":[{"name":"stibbons.tar.gz","size":1,"state":"uploaded"}]}]'
    _run -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 1 "$RC" "a published but incomplete release fails"
    assert_contains "$OUT" "sbom-minimal.json" "it names a missing asset"
    assert_contains "$OUT" "(release notes)" "it names the missing notes"
    assert_equals 0 "$(_writes)" "and changes nothing"

    _setup '[{"id":5,"tag_name":"v1.2.3","draft":true,"body":"","assets":[]},{"id":6,"tag_name":"v1.2.3","draft":true,"body":"","assets":[]}]'
    _run -- "$TAG" notes.md "${FILES[@]}"
    assert_equals 1 "$RC" "two releases for one tag fail instead of picking one"
    assert_equals 0 "$(_writes)" "and changes nothing"
}

test_rehearsal() {
    local other='{"id":5,"tag_name":"v1.0.0","draft":true,"body":"","assets":[]}'
    _setup "[$other]"
    _run FAKE_NO_TAG=1 RELEASE_SHA= -- --rehearse rehearsal-1 notes.md "${FILES[@]}"
    assert_equals 0 "$RC" "a rehearsal needs no tag ($OUT)"
    assert_contains "$OUT" "all 4 assets" "it checks the filled draft"
    assert_equals 0 "$(command grep -c 'draft=false' "$WORK/calls" || true)" "it never publishes"
    assert_equals 1 "$(command grep -c -- '-X PATCH' "$WORK/calls")" "it tries the update a retry makes"
    assert_equals 5 "$(_state '[.[].id] | join(",")')" "its draft is gone and others are untouched"

    _setup "[$other]"
    _run FAKE_DROP=sbom-minimal.json -- --rehearse rehearsal-1 notes.md "${FILES[@]}"
    assert_equals 1 "$RC" "a rehearsal reports an incomplete draft"
    assert_equals 5 "$(_state '[.[].id] | join(",")')" "and still deletes it"

    # A cancelled workflow run gets INT, then TERM. A suite started in the
    # background ignores INT, and bash can't trap a signal it was started
    # ignoring, so that case needs GNU env to undo it.
    local sig
    local -a reset
    for sig in TERM INT; do
        reset=()
        if [ "$sig" = INT ]; then
            /usr/bin/env --default-signal=INT true 2>/dev/null || continue
            reset=(/usr/bin/env --default-signal=INT)
        fi
        _setup "[$other]"
        _run "FAKE_UPLOAD=$sig" ${reset[@]+"${reset[@]}"} -- --rehearse rehearsal-1 notes.md "${FILES[@]}"
        assert_equals "$((128 + $(kill -l "$sig")))" "$RC" "a rehearsal stopped by $sig reports it"
        assert_equals 1 "$(command grep -c 'release upload' "$WORK/calls")" "it had started uploading ($sig)"
        assert_equals 5 "$(_state '[.[].id] | join(",")')" "and its draft is deleted ($sig)"
    done

    _setup '[]'
    _run "FAKE_API_FAIL=DELETE repos/o/r/releases/77" -- --rehearse rehearsal-1 notes.md "${FILES[@]}"
    assert_equals 1 "$RC" "a draft left behind fails the rehearsal"

    _setup '[]'
    _run -- --rehearse "$TAG" notes.md "${FILES[@]}"
    assert_equals 1 "$RC" "a rehearsal refuses a v* tag"
    assert_equals 0 "$(command wc -l <"$WORK/calls" | command tr -d ' ')" "before anything is sent to GitHub"

    _setup '[{"id":5,"tag_name":"rehearsal-1","draft":true,"body":"","assets":[]}]'
    _run -- --rehearse rehearsal-1 notes.md "${FILES[@]}"
    assert_equals 1 "$RC" "a rehearsal refuses a release it didn't create"
    assert_equals 5 "$(_state '[.[].id] | join(",")')" "and leaves it alone"
}

run_test test_fresh_release "a new release is filled as a draft, then published"
run_test test_leftover_draft_is_reused "a leftover draft is finished"
run_test test_failures_publish_nothing "no failure ends in a published release"
run_test test_moved_tag_is_not_published "a tag that isn't on the built commit is not published"
run_test test_failed_run_can_be_repeated "a failed run can be repeated"
run_test test_local_files_are_checked_first "local files are checked before GitHub is touched"
run_test test_published_release "a published release is verified, never changed"
run_test test_rehearsal "a rehearsal cleans up and never publishes"

generate_report
