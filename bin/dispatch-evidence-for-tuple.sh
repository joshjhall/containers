#!/usr/bin/env bash
# Start one luggage evidence run (evidence-run.yml) for the base-image tuples
# that were just rebuilt to a new digest (#640).
#
# Invoked by build-base-images.yml after the images are published + signed.
# Evidence freshness rides on `image_digest`: a rebuilt base image is
# content-addressed to a new digest and should yield a new `tested[]` row. But
# evidence-run.yml's triggers are path-scoped to source dirs, so a CVE-patch
# rebuild (new digest, identical Dockerfile) fires nothing on its own. This
# script closes that loop: it collects a cell for each luggage-managed tool that
# claims a rebuilt tuple `supported`, unless the newest passing evidence already
# records that exact digest, and dispatches ONE run for all of them. One run per
# cell cancelled each other in evidence-run.yml's queue (#2110).
#
# Two-layer idempotency:
#   - Dispatch layer (here): skip when the new digest already equals the newest
#     passing `tested[]` digest for the cell, so an identical rebuild fires no
#     workflow at all.
#   - Ingest layer (bin/ingest-evidence-batch.sh): even a redundant dispatch
#     no-ops on the (os, os_version, arch, image_digest) dedup key.
#
# Cross-repo ordering: ingest drops a row whose
# `tools/<slug>/versions/<version>.json` is missing in containers-db. So this
# script first checks the sibling catalog; if the version isn't published yet it
# logs a clean deferral (the sibling scanner adds it independently) and moves on.
#
# Usage:
#   bin/dispatch-evidence-for-tuple.sh --digests-dir <dir> \
#       [--image-tag <tag>] [--dry-run]
#   bin/dispatch-evidence-for-tuple.sh --tuple <os>-<os_version>-<arch> \
#       --digest <sha256:...> [--image-tag <tag>] [--dry-run]
#
#   --digests-dir  one file per rebuilt tuple: named after it, holding its digest
#
# Exit: 0 ok (incl. nothing to dispatch), 2 usage error, 1 when the dispatch was
# refused, containers-db could not be read, or a file in --digests-dir is
# malformed. The other tuples are still dispatched in that last case.
#
# Env overrides:
#   EVIDENCE_IMAGE_TAG   base-image tag          (default: latest)
#   EVIDENCE_REPO        workflow repo           (default: joshjhall/containers)
#   CONTAINERS_DB_REPO   sibling catalog repo    (default: joshjhall/containers-db)
#   DISPATCH_PROJECT_ROOT  repo root override    (default: this script's ../)
set -euo pipefail

# Luggage-managed tools as `catalog_slug:DOCKERFILE_ARG`. Add a row when a
# feature script (lib/features/<tool>.sh) starts delegating installation to
# `luggage install <tool>@<version>`. Today: Rust only. Mirrors
# bin/dispatch-evidence.sh — keep the two tables in sync until a third consumer
# justifies factoring them out.
LUGGAGE_TOOLS=(
    "rust:RUST_VERSION"
)

EVIDENCE_REPO="${EVIDENCE_REPO:-joshjhall/containers}"
CONTAINERS_DB_REPO="${CONTAINERS_DB_REPO:-joshjhall/containers-db}"
EVIDENCE_IMAGE_TAG="${EVIDENCE_IMAGE_TAG:-latest}"
# GitHub CLI, overridable for tests (a fake `gh` injected by absolute path).
GH="${GH:-gh}"

PROJECT_ROOT="${DISPATCH_PROJECT_ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"

# shellcheck source=bin/lib/dispatch-evidence.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/dispatch-evidence.sh"

TUPLE=""
DIGEST=""
DIGESTS_DIR=""
DRY_RUN=false

usage() {
    command sed -n '2,43p' "${BASH_SOURCE[0]}"
}

while [ $# -gt 0 ]; do
    case "$1" in
        --tuple)
            TUPLE="$2"
            shift 2
            ;;
        --digest)
            DIGEST="$2"
            shift 2
            ;;
        --digests-dir)
            DIGESTS_DIR="$2"
            shift 2
            ;;
        --image-tag)
            EVIDENCE_IMAGE_TAG="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            echo "unknown argument: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

# Rebuilt tuples and their digests, index for index.
TUPLES=()
DIGESTS=()

# Queue one rebuilt tuple; 1 if it is malformed. Validate up front, with the same
# guards evidence-run.yml applies before recording a row (a sha256 digest, exactly
# three dash-separated parts): the build emitted something unexpected. Quote what
# it was: a raw newline would let the rest be read as a workflow command.
add_tuple() {
    local tuple="$1" digest="$2"
    if [[ ! "$digest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        printf '::error::digest of %q is not a sha256:<64 hex>: %q\n' "$tuple" "$digest" >&2
        return 1
    fi
    if [[ ! "$tuple" =~ ^[A-Za-z0-9._]+-[A-Za-z0-9._]+-[A-Za-z0-9._]+$ ]]; then
        printf '::error::tuple has unexpected shape: %q (want <os>-<os_version>-<arch>)\n' "$tuple" >&2
        return 1
    fi
    TUPLES+=("$tuple")
    DIGESTS+=("$digest")
}

failed=0
if [ -n "$DIGESTS_DIR" ]; then
    if [ -n "$TUPLE$DIGEST" ]; then
        echo "error: --digests-dir replaces --tuple and --digest" >&2
        exit 2
    fi
    for file in "$DIGESTS_DIR"/*; do
        [ -f "$file" ] || continue
        # One bad file must not hold back the other tuples.
        add_tuple "$(basename "$file")" "$(<"$file")" || failed=1
    done
    if [ "${#TUPLES[@]}" -eq 0 ] && [ "$failed" -eq 0 ]; then
        echo "::warning::no published digests in ${DIGESTS_DIR}; no evidence run started"
        exit 0
    fi
else
    if [ -z "$TUPLE" ] || [ -z "$DIGEST" ]; then
        echo "error: --digests-dir, or --tuple and --digest are required" >&2
        exit 2
    fi
    add_tuple "$TUPLE" "$DIGEST" || exit 2
fi

# Current value of a Dockerfile ARG on the checked-out tree.
arg_value() {
    local arg="$1"
    command grep -E "^ARG ${arg}=" "$PROJECT_ROOT/Dockerfile" |
        command head -1 | command cut -d= -f2 | command tr -d '"'
}

# Does the tool's support_matrix claim this tuple `supported`? Apply the
# reconciler's wildcard rule: a row with no `os_version` matches any version of
# that os. Reads JSON on stdin.
tuple_is_supported() {
    command jq -e --arg os "$OS" --arg osv "$OSV" --arg arch "$ARCH" '
        [ .support_matrix[]?
          | select(.os == $os and .arch == $arch
                   and ((.os_version // null) == null or .os_version == $osv)
                   and .status == "supported") ] | length > 0
    ' >/dev/null
}

# Newest (by tested_at) passing tested[] row's image_digest for this cell, or ""
# if none. A failed row's digest must not suppress a fresh re-test, so restrict
# to result == "pass". Reads JSON on stdin.
newest_tested_digest() {
    command jq -r --arg os "$OS" --arg osv "$OSV" --arg arch "$ARCH" '
        [ .tested[]?
          | select(.os == $os and .arch == $arch
                   and ((.os_version // null) == null or .os_version == $osv)
                   and .result == "pass" and (.image_digest != null)) ]
        | sort_by(.tested_at) | last | (.image_digest // "")
    '
}

cells=()
for entry in "${LUGGAGE_TOOLS[@]}"; do
    slug="${entry%%:*}"
    arg="${entry##*:}"

    # `|| true`: arg_value's grep exits 1 when the ARG is absent, which would
    # abort the script under `set -e` before the emptiness check below.
    version="$(arg_value "$arg" || true)"
    if [ -z "$version" ]; then
        echo "warning: no value for ${arg} in Dockerfile; skipping ${slug}" >&2
        continue
    fi

    rc=0
    version_json="$(fetch_version_json "$slug" "$version")" || rc=$?
    if [ "$rc" -eq 3 ]; then
        echo "PLAN defer ${slug} ${version}"
        echo "evidence deferred: containers-db lacks ${slug}@${version} (sibling scanner will add it)"
        continue
    elif [ "$rc" -ne 0 ]; then
        failed=1
        continue
    fi

    for i in "${!TUPLES[@]}"; do
        tuple="${TUPLES[$i]}"
        digest="${DIGESTS[$i]}"
        IFS='-' read -r OS OSV ARCH <<<"$tuple"

        if ! tuple_is_supported <<<"$version_json"; then
            echo "skip: ${slug}@${version} does not claim ${tuple} supported"
            continue
        fi
        if [ "$(newest_tested_digest <<<"$version_json")" = "$digest" ]; then
            echo "no-op: ${slug}@${version} on ${tuple}: newest tested digest already == ${digest}"
            continue
        fi

        if [ "$DRY_RUN" = true ]; then
            echo "PLAN dispatch ${slug} ${version} (tuple=${tuple} digest=${digest})"
        else
            echo "dispatching evidence for ${slug}@${version} on ${tuple}"
        fi
        cells+=("$(evidence_cell "$slug" "$version" "$tuple")")
    done
done

if [ "${#cells[@]}" -gt 0 ] && [ "$DRY_RUN" = false ]; then
    printf '%s\n' "${cells[@]}" | dispatch_cells || exit 1
fi

echo "evidence dispatch complete (${#cells[@]} cell(s) in one run)"
exit "$failed"
