#!/usr/bin/env bash
# publish-github-release.sh — create a tag's GitHub Release with everything
# attached, publishing it only once it is complete (#2076).
#
# Releases in this repo are immutable once published, so a file that is missing
# at that moment is missing for good. The release is therefore built as a draft,
# read back, and published last. Any failure before that leaves a draft (or
# nothing), and running this again picks up from there.
#
# Usage:
#   publish-github-release.sh [--rehearse] TAG NOTES_FILE ASSET...
#
#   --rehearse  Create the draft, attach and check everything, then delete the
#               draft. Never publishes. TAG must not start with "v".
#
# Environment: GH_REPO (owner/name) and gh authentication are required.
#              RELEASE_SHA is the commit the assets were built from; required
#              unless rehearsing. TAG must point at it.
#              RELEASE_RETRY_DELAY is the seconds before the first upload retry,
#              a whole number; it doubles after each failure.
#
# Exit: 0 when the release is published and complete (or the rehearsal passed),
#       1 on any failure, 2 on wrong usage.

set -euo pipefail

UPLOAD_ATTEMPTS=3
RETRY_DELAY="${RELEASE_RETRY_DELAY:-10}"

_die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

_usage() {
    printf 'Usage: %s [--rehearse] TAG NOTES_FILE ASSET...\n' "${0##*/}" >&2
    exit 2
}

REHEARSE=false
if [ "${1:-}" = "--rehearse" ]; then
    REHEARSE=true
    shift
fi
[ $# -ge 3 ] || _usage
TAG="$1"
NOTES="$2"
shift 2
ASSETS=("$@")

[ -n "${GH_REPO:-}" ] || _die "GH_REPO is not set"
if [ "$REHEARSE" = true ] && [[ "$TAG" == v* ]]; then
    _die "a rehearsal can't use a release tag ($TAG)"
fi
[ "$REHEARSE" = true ] || [ -n "${RELEASE_SHA:-}" ] || _die "RELEASE_SHA is not set"
[[ "$RETRY_DELAY" =~ ^(0|[1-9][0-9]*)$ ]] ||
    _die "RELEASE_RETRY_DELAY must be a whole number of seconds, not '$RETRY_DELAY'"
API="repos/$GH_REPO/releases"

# An unmatched glob arrives here as a literal name, so this catches it too.
for file in "$NOTES" "${ASSETS[@]}"; do
    [ -s "$file" ] || _die "missing or empty file: $file"
done

# _missing_assets ID CHECK_SIZE: print each expected asset the release lacks.
# Sizes only match files from this run: SBOMs differ each time they're made.
_missing_assets() {
    local remote names file name want
    remote="$(command gh api --paginate "$API/$1/assets?per_page=100" \
        --jq '.[] | select(.state == "uploaded") | "\(.name)\t\(.size)"')" || return 1
    names="$(command cut -f1 <<<"$remote")"
    for file in "${ASSETS[@]}"; do
        name="${file##*/}"
        want="$name"$'\t'
        if [ "$2" = true ]; then
            want+="$(command wc -c <"$file" | command tr -d ' ')"
            command grep -qxF -- "$want" <<<"$remote" || printf '%s\n' "$name"
        else
            command grep -qxF -- "$name" <<<"$names" || printf '%s\n' "$name"
        fi
    done
}

# _check_no_extras ID: fail if the release holds a file this run didn't make.
# Once published it is there for good, looking like something CI built.
_check_no_extras() {
    local names name file extra=""
    names="$(command gh api --paginate "$API/$1/assets?per_page=100" --jq '.[].name')" ||
        _die "could not read the assets of release $1"
    while IFS= read -r name; do
        [ -n "$name" ] || continue
        for file in "${ASSETS[@]}"; do
            [ "$name" != "${file##*/}" ] || continue 2
        done
        extra+="$name"$'\n'
    done <<<"$names"
    [ -z "$extra" ] && return 0
    printf 'Unexpected files on the %s release:\n%s' "$TAG" "$extra" >&2
    return 1
}

# _check_complete ID CHECK_SIZE: fail unless the notes and every asset are there.
_check_complete() {
    local missing body
    missing="$(_missing_assets "$1" "$2")" || _die "could not read the assets of release $1"
    body="$(command gh api "$API/$1" --jq '.body // ""')" || _die "could not read release $1"
    [ -n "$body" ] || missing="${missing:+$missing$'\n'}(release notes)"
    [ -z "$missing" ] && return 0
    printf 'Missing from the %s release:\n%s\n' "$TAG" "$missing" >&2
    return 1
}

# _check_tag: fail unless the tag still points at the commit that was built.
# Release tags are annotated, so git/ref/tags would return the tag's own SHA.
_check_tag() {
    local sha
    sha="$(command gh api "repos/$GH_REPO/commits/refs/tags/$TAG" --jq .sha)" ||
        _die "could not find the commit of tag $TAG in $GH_REPO; $TAG was not published"
    [ "$sha" = "$RELEASE_SHA" ] ||
        _die "tag $TAG points at $sha, but the files were built from $RELEASE_SHA; $TAG was not published"
}

# _update_draft: give the draft this run's title and notes. An edit without
# tag_name would detach the draft from its tag.
_update_draft() {
    command gh api -X PATCH "$API/$ID" -f "tag_name=$TAG" -f "name=$TAG" \
        -F prerelease=false -F "body=@$NOTES" --silent || _die "could not update the draft"
}

# The list includes drafts, which the by-tag endpoint hides. It also tells "no
# release" (empty) apart from an API error (non-zero).
found="$(TAG="$TAG" command gh api --paginate "$API?per_page=100" \
    --jq '.[] | select(.tag_name == env.TAG) | "\(.id) \(.draft)"')" ||
    _die "could not list the releases of $GH_REPO"
[ "$(command grep -c . <<<"$found")" -le 1 ] ||
    _die "$TAG has more than one release; delete the extra drafts and re-run"
read -r ID IS_DRAFT <<<"$found" || true

if [ "$REHEARSE" = true ] && [ -n "$ID" ]; then
    _die "$TAG already has a release; a rehearsal only touches its own draft"
fi

if [ "$IS_DRAFT" = "false" ]; then
    ok=true
    _check_complete "$ID" false || ok=false
    _check_no_extras "$ID" || ok=false
    [ "$ok" = true ] || _die "$TAG is already published and can't be amended"
    printf '%s is already published and complete.\n' "$TAG"
    exit 0
fi

if [ "$REHEARSE" = false ]; then
    # Publishing would otherwise create a missing tag.
    _check_tag
fi

if [ -n "$ID" ]; then
    printf 'Reusing the unpublished draft %s for %s.\n' "$ID" "$TAG"
    _update_draft
else
    ID="$(command gh api -X POST "$API" -f "tag_name=$TAG" -f "name=$TAG" \
        -F "body=@$NOTES" -F draft=true --jq .id)" || _die "could not create the draft"
    [ -n "$ID" ] || _die "GitHub returned no id for the new draft"
    printf 'Created draft %s for %s.\n' "$ID" "$TAG"
fi

if [ "$REHEARSE" = true ]; then
    _delete_draft() {
        local rc=$?
        trap - EXIT
        if command gh api -X DELETE "$API/$ID" --silent; then
            printf 'Deleted the rehearsal draft %s.\n' "$ID"
        else
            printf 'ERROR: could not delete the rehearsal draft %s\n' "$ID" >&2
            rc=1
        fi
        exit "$rc"
    }
    trap _delete_draft EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    # Only a retry updates a draft, so rehearse that call here.
    _update_draft
fi

attempt=1
until command gh release upload "$TAG" "${ASSETS[@]}" --clobber -R "$GH_REPO"; do
    [ "$attempt" -lt "$UPLOAD_ATTEMPTS" ] || _die "upload failed $attempt times; $TAG was not published"
    printf 'Upload attempt %s failed, retrying in %ss.\n' "$attempt" "$RETRY_DELAY" >&2
    command sleep "$RETRY_DELAY"
    RETRY_DELAY=$((RETRY_DELAY * 2))
    attempt=$((attempt + 1))
done

_check_complete "$ID" true || _die "the draft is incomplete; $TAG was not published"
_check_no_extras "$ID" || _die "remove those files from the draft and re-run; $TAG was not published"
printf 'The draft has its notes and all %s assets.\n' "${#ASSETS[@]}"

if [ "$REHEARSE" = true ]; then
    printf 'Rehearsal passed; nothing was published.\n'
    exit 0
fi

# Again, because the tag may have moved during the upload.
_check_tag

# make_latest=legacy lets GitHub pick "Latest" by date and version. The default
# takes whatever is published last, and a retried release can finish after a
# newer one.
state="$(command gh api -X PATCH "$API/$ID" -f "tag_name=$TAG" -F draft=false -f make_latest=legacy \
    --jq '"\(.draft) \(.tag_name)"')" || _die "could not publish $TAG; re-run to retry"
[ "$state" = "false $TAG" ] || _die "GitHub did not publish $TAG as asked (draft, tag: $state)"
printf 'Published %s.\n' "$TAG"
