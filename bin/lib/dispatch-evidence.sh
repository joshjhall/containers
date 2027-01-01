#!/usr/bin/env bash
# Shared by bin/dispatch-evidence.sh (version bump) and
# bin/dispatch-evidence-for-tuple.sh (base-image rebuild): read a version's
# containers-db entry, and start ONE evidence run for a list of cells (#2110).
#
# One run, never one per cell: runs share a concurrency group, so a burst used
# to cancel all but its first and last, and each run is its own containers-db PR.
#
# Callers set GH, CONTAINERS_DB_REPO, EVIDENCE_REPO and EVIDENCE_IMAGE_TAG.

# fetch_version_json <tool> <version> prints tools/<tool>/versions/<version>.json
# from the sibling catalog. Exit 3 when containers-db has no such version (a
# clean deferral), 1 on any other failure: a network or permission error, or
# content that is not a JSON object (the API returns none for a file over 1 MB),
# is not "not published yet", and reading it that way would silently skip every
# cell. GitHub also answers 404 for a repository it will not show, so a 404 only
# counts while the catalog itself is readable.
fetch_version_json() {
    local slug="$1" version="$2" content json err_file err
    err_file="$(command mktemp)"
    if content="$("$GH" api "repos/${CONTAINERS_DB_REPO}/contents/tools/${slug}/versions/${version}.json" \
        --jq '.content' 2>"$err_file")"; then
        command rm -f "$err_file"
        if json="$(command base64 -d <<<"$content" 2>/dev/null)" &&
            command jq -e 'type == "object"' >/dev/null 2>&1 <<<"$json"; then
            command printf '%s\n' "$json"
            return 0
        fi
        echo "::error::${slug}@${version} in ${CONTAINERS_DB_REPO} is empty or not valid JSON" >&2
        return 1
    fi
    err="$(command cat "$err_file")"
    command rm -f "$err_file"
    if [[ "$err" == *"HTTP 404"* ]]; then
        err="$("$GH" api "repos/${CONTAINERS_DB_REPO}/contents/tools" --silent 2>&1)" && return 3
    fi
    echo "::error::could not read ${slug}@${version} from ${CONTAINERS_DB_REPO}: ${err//$'\n'/ }" >&2
    return 1
}

# evidence_cell <tool> <version> <tuple> prints one cell as compact JSON.
evidence_cell() {
    command jq -cn --arg tool "$1" --arg version "$2" --arg tuple "$3" \
        '{tool: $tool, version: $version, tuple: $tuple}'
}

# dispatch_cells reads cells on stdin, one JSON object per line, and starts one
# evidence run for all of them. Returns 1, naming the cells, when it is refused.
dispatch_cells() {
    local cells
    cells="$(command jq -cs .)" || return 1
    "$GH" workflow run evidence-run.yml --repo "$EVIDENCE_REPO" \
        -f cells="$cells" \
        -f image_tag="$EVIDENCE_IMAGE_TAG" \
        -f dry_run=false && return 0
    echo "::error::could not start the evidence run; no evidence for: $(
        command jq -r 'map("\(.tool)@\(.version) on \(.tuple)") | join(", ")' <<<"$cells"
    )" >&2
    return 1
}
