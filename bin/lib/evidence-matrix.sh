#!/usr/bin/env bash
# Evidence matrix for push-triggered evidence runs (#1111).
#
# Emits the GitHub Actions matrix (`{"include":[...]}`) of every evidence cell
# a luggage-managed tool should have, computed from the vendored catalog
# rather than hard-coded:
#
#   versions = the NEWEST PATCH of each minor, from the catalog's
#              `minimum_recommended` floor up. That is what `RUST_VERSION=X.Y`
#              installs, so it is what evidence has to cover; exact pins to
#              superseded patches stay installable but are not re-tested.
#   tuples   = the version's support_matrix `supported` cells ∩ tuples with a
#              base-images/<os>/<os_version>/<arch>/Dockerfile. A claim with no
#              base image cannot run; a base image nothing claims is not tested.
#
# Same claimed ∩ available rule as bin/dispatch-evidence.sh, applied to the
# whole catalog instead of one bumped version.
#
# Only PENDING cells are emitted: those with no passing `tested[]` row for that
# tuple and no failing row newer than EVIDENCE_FAIL_COOLDOWN_DAYS (default 7).
# A cell that failed before the cooldown is retried, but after every
# never-tested cell, so a persistent failure cannot take cap budget from
# untested work (#1326). Evidence comes from EVIDENCE_TESTED_SOURCE when set (see
# _em_published_evidence): the vendored snapshot never receives `tested[]`
# rows, so judging against it re-ran the same oldest cells forever (#1319).
# Re-running a covered cell is a no-op at ingest (the dedup key matches),
# so it would only burn runners — and the full product (18 versions x 18
# tuples = 324) exceeds GitHub's 256-job matrix cap outright. A base-image
# rebuild re-evidences its tuple separately (dispatch-evidence-for-tuple.sh).
# `max_cells` caps one run; the backlog drains over successive pushes, oldest
# versions first so the floor gets covered before the newest release (within
# each group: never-tested cells, then stale-failure retries).
#
# evidence_matrix covers one tool; evidence_matrix_all (what the workflow runs)
# merges every luggage tool in the catalog under one cap (#1341).
#
# Sourced by .github/workflows/evidence-run.yml and tests/unit/bin/lib/evidence-matrix{,-all}.sh.
# Requires jq.

# _em_arch_plumbing <arch> — "<runner> <runtime> <rust_target>" for an arch.
#   native   → arch-matched runner, no docker --platform.
#   emulated → ubuntu-26.04 + QEMU + docker run --platform.
# rust_target is the triple luggage/record-evidence are BUILT for, whatever
# tool the leg installs (#1341).
_em_arch_plumbing() {
    case "$1" in
        amd64) echo "ubuntu-26.04 native x86_64-unknown-linux-musl" ;;
        arm64) echo "ubuntu-26.04-arm native aarch64-unknown-linux-musl" ;;
        *) return 1 ;;
    esac
}

# _em_available_tuples <project_root> — every base-image tuple slug whose
# Dockerfile exists AND, when EVIDENCE_PUBLISHED_CHECK names a command, whose
# image that command reports published (it gets the slug, exit 0 = published).
#
# A Dockerfile is not an image: on the merge that adds a tuple, this matrix
# and the base-image publish start together, so without the check the first
# run queued cells for images that did not exist yet and failed pulling them
# (#1113: 12 new tuples, ~130 doomed cells). Unpublished tuples stay pending
# and run on a later push, or via dispatch-evidence-for-tuple.sh once
# published. Unset in unit tests (hermetic); evidence-run.yml sets it.
_em_available_tuples() {
    local f rel slug
    for f in "$1"/base-images/*/*/*/Dockerfile; do
        [ -e "$f" ] || continue
        rel="${f#"$1"/base-images/}"
        rel="${rel%/Dockerfile}"
        slug="${rel//\//-}"
        if [ -n "${EVIDENCE_PUBLISHED_CHECK:-}" ] && ! "$EVIDENCE_PUBLISHED_CHECK" "$slug"; then
            command echo "evidence_matrix: base-$slug not published yet; its cells stay pending" >&2
            continue
        fi
        command echo "$slug"
    done
}

# _em_available_tuples_json <project_root> — the same tuples as a JSON array.
# Captured, not piped: without pipefail a first-stage failure would read as
# "no tuples" (#1365).
_em_available_tuples_json() {
    local tuples
    tuples="$(_em_available_tuples "$1")" || return 1
    command jq -cnR '[inputs | select(. != "")]' <<<"$tuples"
}

# shellcheck source=bin/lib/evidence-epoch.sh
source "$(dirname "${BASH_SOURCE[0]}")/evidence-epoch.sh"

# _EM_EVIDENCE_JQ — jq defs shared by the published and vendored paths, so the
# fail policy is computed in one place. `em_evidence` reduces an array of
# tested[] rows to {pass: ["os-osv-arch", ...], fail: {"os-osv-arch": <newest
# fail epoch>}}. Fail ages come from evidence_epoch_at($now)
# (bin/lib/evidence-epoch.sh), the same parse ingest uses to order repeated
# failures: a missing, unparsable, or future (#1356) tested_at reads as epoch
# 0, a stale failure (retried last).
_EM_EVIDENCE_JQ="$_EVIDENCE_EPOCH_JQ"'
def em_cell: "\(.os)-\(.os_version // "")-\(.arch)";
def em_evidence($now):
    { pass: ([ .[] | select(.result == "pass") | em_cell ] | unique),
      fail: (reduce (.[] | select(.result == "fail")) as $r ({};
                ($r | em_cell) as $c | .[$c] = ([.[$c] // 0, ($r | evidence_epoch_at($now))] | max))) };
'

# _EM_SOURCE_BUILD_JQ — whether a cell compiles its tool from source (#1569),
# shared by the matrix (_em_tool_cells) and the dispatch path
# (evidence_cell_source_build) so both judge a cell the same way. Applied to a
# version object: the method luggage would pick for the tuple is the FIRST
# install_methods[] whose platform predicate matches
# (crates/luggage/src/resolver.rs, platform::matches_predicate: each of
# os/os_version/arch is a string or an array, an absent field or predicate
# matches anything). It is a source build when that method's method_kind is
# `source-build`; no matching method is false (the install then fails fast).
#
# The matrix carries this boolean, NOT a minute count: evidence-run.yml turns
# it into `timeout-minutes: ${{ matrix.source_build && 180 || 30 }}`, a form
# tests/unit/workflow-timeouts.sh can prove bounded without seeing the matrix
# (it can only ever be 180 or 30). Cells also carry the raw `method_kind`
# (em_method_kind; "" when no method matches) so the PR sample can keep one
# cell per method kind (evidence_pr_legs, #1593). Node on alpine runs `make` for far longer
# than the 30 minutes every other method needs (116 minutes observed for
# node@22.22.3 on a hosted runner); a fast tool never gets a 3h ceiling.
_EM_SOURCE_BUILD_JQ='
def em_in($want): . == null or (if type == "array" then index([$want]) != null else . == $want end);
def em_method_kind($os; $osv; $arch):
    [ .install_methods[]?
      | select((.platform // {}) as $p
          | ($p.os | em_in($os)) and ($p.arch | em_in($arch))
            and ($p.os_version == null or ($osv != null and ($p.os_version | em_in($osv))))) ]
    | (.[0].method_kind // "");
def em_source_build($os; $osv; $arch): em_method_kind($os; $osv; $arch) == "source-build";
'

# evidence_cell_source_build <catalog_dir> <tool> <version> <tuple> — prints
# `true` or `false` for one cell (see _EM_SOURCE_BUILD_JQ). evidence_dispatch_matrix
# calls it so a dispatched cell gets the same timeout
# as the push matrix. Exit 1 when the version file is missing or unreadable,
# or the tuple is not os-os_version-arch: the dispatched install would fail
# against the same vendored catalog anyway, and a silent `false` would bring
# back the timeout this exists to avoid.
evidence_cell_source_build() {
    local catalog="$1" tool="$2" version="$3" tuple="$4"
    local file="$catalog/tools/$tool/versions/$version.json"
    local os arch osv rest
    os="${tuple%%-*}"
    arch="${tuple##*-}"
    rest="${tuple#*-}"
    osv="${rest%-*}"
    [ -n "$os" ] && [ -n "$arch" ] && [ -n "$osv" ] && [ "$os" != "$tuple" ] && [ "$osv" != "$rest" ] || {
        command echo "evidence_cell_source_build: tuple must be <os>-<os_version>-<arch>, got '$tuple'" >&2
        return 1
    }
    [ -f "$file" ] || {
        command echo "evidence_cell_source_build: no catalog entry for $tool@$version at $file" >&2
        return 1
    }
    # Not -e: `false` is a valid answer, and -e would turn it into exit 1.
    # Captured so a corrupt file is exit 1 with nothing on stdout, never a
    # partial or empty value handed to the caller's --argjson.
    local out
    out="$(command jq --arg os "$os" --arg osv "$osv" --arg arch "$arch" \
        "$_EM_SOURCE_BUILD_JQ"'em_source_build($os; $osv; $arch)' "$file")" &&
        { [ "$out" = true ] || [ "$out" = false ]; } || {
            command echo "evidence_cell_source_build: unreadable catalog entry for $tool@$version at $file" >&2
            return 1
        }
    command echo "$out"
}

# evidence_dispatch_matrix <catalog_dir> <project_root> [image_tag] [max_cells] — reads a JSON
# array of {tool, version, tuple} on stdin and prints the matrix of a
# workflow_dispatch run (#2110). A cell listed twice runs once: its artifact
# name must be unique. Exit 1, printing nothing, when the list is empty,
# malformed or over max_cells, or any cell cannot be resolved (unknown
# version, or a tuple with no base image in project_root): a cell that
# silently dropped out would never get its evidence.
evidence_dispatch_matrix() {
    local catalog="$1" root="$2" image_tag="${3:-latest}" max_cells="${4:-200}"
    local cells count cell tool version tuple plumbing runner runtime target source_build out=""
    cells="$(command jq -ce '
        def ok: type == "string" and test("\\A[A-Za-z0-9][A-Za-z0-9._-]*\\z");
        if type == "array" and length > 0
           and all(.[]; type == "object" and (.tool | ok) and (.version | ok) and (.tuple | ok))
        then map({tool, version, tuple}) | unique else empty end' 2>/dev/null)" || {
        command echo "evidence_dispatch_matrix: want a non-empty JSON array of {tool, version, tuple}" >&2
        return 1
    }
    count="$(command jq length <<<"$cells")"
    [ "$count" -le "$max_cells" ] || {
        command echo "evidence_dispatch_matrix: $count cells is over the limit of $max_cells" >&2
        return 1
    }
    while IFS= read -r cell; do
        IFS=$'\t' read -r tool version tuple < <(command jq -r '[.tool, .version, .tuple] | @tsv' <<<"$cell")
        [[ "$tuple" =~ ^([^-]+)-([^-]+)-([^-]+)$ ]] &&
            [ -f "$root/base-images/${tuple//-//}/Dockerfile" ] || {
                command echo "evidence_dispatch_matrix: no base image for tuple '$tuple'" >&2
                return 1
            }
        source_build="$(evidence_cell_source_build "$catalog" "$tool" "$version" "$tuple")" || return 1
        plumbing="$(_em_arch_plumbing "${tuple##*-}")" || {
            command echo "evidence_dispatch_matrix: unsupported arch in tuple '$tuple'" >&2
            return 1
        }
        read -r runner runtime target <<<"$plumbing"
        out+="$(command jq -c --arg tag "$image_tag" --arg arch "${tuple##*-}" \
            --arg runner "$runner" --arg runtime "$runtime" --arg target "$target" \
            --argjson source_build "$source_build" \
            '. + {image_tag: $tag, arch: $arch, runtime: $runtime, runner: $runner,
                  rust_target: $target, source_build: $source_build}' <<<"$cell")"$'\n' || return 1
    done < <(command jq -c '.[]' <<<"$cells")
    command jq -cs '{include: .}' <<<"$out"
}

# _em_published_evidence <tool> <out_file> <now> — writes the evidence per version
# from EVIDENCE_TESTED_SOURCE to out_file, as {"<version>": <em_evidence>}.
# now (epoch seconds) is the clock that decides a future tested_at (#1356).
# The source is a colon-separated list of
# directories laid out like containers-db (tools/<tool>/versions/*.json); rows
# from all of them are unioned. evidence-run.yml passes containers-db main plus
# the rows each still-open evidence/batch/* PR adds (evidence_pr_rows), so cells
# a previous run evidenced count as covered while its auto-merge is pending.
#
# Writes `null` when the variable is unset (unit tests, local runs): the
# vendored `tested[]` decides, as before. When a listed directory holds no
# version files or unparsable JSON, it fails: an unreadable source must not
# turn into "every cell pending", which is the silent re-test loop #1319 fixed.
#
# One exception (#1341): a LATER source (an open ingest PR's rows, see
# evidence_pr_rows) that has a readable tools/ tree but no tools/<tool>/ adds
# no rows for that tool: the PR did not touch it, or was branched before the
# tool reached containers-db. That is not the same as being unreadable, so it
# contributes nothing for that tool instead of failing every tool's matrix.
# The first source (containers-db main) stays strict, as does any source with
# no tools/ at all.
#
# Main missing tools/<tool> means the tool was vendored before its
# containers-db PR merged. The drift gate (#815, check-catalog-drift.sh) only
# reports and skips a vendored-only tool, so nothing upstream blocks that
# order. That failure gets its own message naming the tool and the fix
# (#1365), because it fails every tool's matrix, not just that tool's.
#
# A version file that is not exactly one JSON object with a string .version
# and a .tested that is absent or an array (so an empty file, or a null
# .tested) fails too (#1329), and the message names the file.
# Skipping it would make that version's cells pending, which is the same
# re-test loop. The check is explicit, so it does not depend on how a given
# jq release handles a null object key. A file that cannot be opened (EACCES,
# a broken symlink) gets a "cannot read" message instead of the shape hint,
# and a parse error's jq message (with its line and column) follows the named
# line (#1463).
#
# A file, not a jq argument: the map grows with containers-db and one argv
# string is capped at 128 KiB.
_EM_VERSION_FILE_OK_JQ='
def em_version_file_ok:
    type == "object" and (.version | type) == "string"
    and ((has("tested") | not) or (.tested | type) == "array");
'
_em_published_evidence() {
    local tool="$1" out="$2" now="$3"
    if [ -z "${EVIDENCE_TESTED_SOURCE:-}" ]; then
        command echo null >"$out"
        return 0
    fi
    local src dir files=() found srcs i f errf ferr
    IFS=: read -r -a srcs <<<"$EVIDENCE_TESTED_SOURCE"
    for i in "${!srcs[@]}"; do
        src="${srcs[$i]}"
        dir="$src/tools/$tool/versions"
        found=("$dir"/*.json)
        # -e follows symlinks: a dangling first match is a file to name, not
        # an empty directory (#1463).
        if [ ! -e "${found[0]}" ] && [ ! -L "${found[0]}" ]; then
            if [ "$i" -gt 0 ] && [ -d "$src/tools" ] && [ ! -e "$src/tools/$tool" ]; then
                command echo "evidence_matrix: $src has no tools/$tool; it adds no $tool evidence" >&2
                continue
            fi
            if [ "$i" -eq 0 ] && [ -d "$src/tools" ] && [ ! -e "$src/tools/$tool" ]; then
                command echo "evidence_matrix: $src has no tools/$tool; $tool was vendored before containers-db main has it — merge its containers-db PR first" >&2
                return 1
            fi
            command echo "evidence_matrix: no published evidence for $tool at $dir (EVIDENCE_TESTED_SOURCE)" >&2
            return 1
        fi
        files+=("${found[@]}")
    done
    # A source listed twice names the same file twice, which the per-file
    # count below would read as two documents in one file. Its rows union
    # to the same evidence anyway, so drop the repeat.
    local -A seen=()
    local -a uniq=()
    for f in "${files[@]}"; do
        [ -n "${seen[$f]:-}" ] && continue
        seen[$f]=1
        uniq+=("$f")
    done
    files=("${uniq[@]}")
    # The batch's stderr sidecar is its own mktemp: a name derived from out
    # could already exist (as a directory, say), and the failed redirect would
    # read as an evidence failure (#1463).
    errf="$(command mktemp)" || {
        command echo "evidence_matrix: cannot create a scratch file for $tool evidence" >&2
        return 1
    }
    # Slurping drops an empty file and splits one holding two documents, so
    # values are counted per file (input_filename): a total count would let
    # an empty file and a two-document one cancel out.
    command jq -cn --argjson now "$now" --argjson n "${#files[@]}" "$_EM_EVIDENCE_JQ$_EM_VERSION_FILE_OK_JQ"'
        [inputs | {f: input_filename, v: .}] | group_by(.f)
        | if length == $n and all(length == 1 and (.[0].v | em_version_file_ok))
          then map(.[0].v) else error("malformed version file") end
        | group_by(.version)
        | map({key: .[0].version, value: ([ .[].tested // [] | .[] ] | em_evidence($now))})
        | from_entries
    ' "${files[@]}" >"$out" 2>"$errf" && {
        command rm -f "$errf"
        return 0
    }

    # Failure path only: one jq per file to name the culprit (#1329). jq's
    # own message is kept for the case no file check explains.
    for f in "${files[@]}"; do
        # Access, not content: the shape hint would send the operator to the
        # wrong place (#1463).
        if [ ! -f "$f" ] || [ ! -r "$f" ]; then
            command echo "evidence_matrix: cannot read published evidence for $tool: $f" >&2
            command rm -f "$errf"
            return 1
        fi
        # A shape failure is just -e false and writes nothing; a parse error
        # leaves jq's message, which says where the file broke.
        ferr="$(command jq -ne "$_EM_VERSION_FILE_OK_JQ"'[inputs] | length == 1 and (.[0] | em_version_file_ok)' "$f" 2>&1 >/dev/null)" || {
            # test -r asks access(2); a FUSE overlay or a root-squashed mount
            # can pass that and still refuse the open itself.
            case "$ferr" in
                *"Could not open"*)
                    command echo "evidence_matrix: cannot read published evidence for $tool: $f" >&2
                    command printf '%s\n' "$ferr" >&2
                    command rm -f "$errf"
                    return 1
                    ;;
            esac
            command echo "evidence_matrix: unreadable published evidence for $tool: $f (must be one JSON object with a string .version and, if present, an array .tested)" >&2
            [ -z "$ferr" ] || command printf '%s\n' "$ferr" >&2
            command rm -f "$errf"
            return 1
        }
    done
    command echo "evidence_matrix: unreadable published evidence for $tool in $EVIDENCE_TESTED_SOURCE" >&2
    command cat "$errf" >&2
    command rm -f "$errf"
    return 1
}

# evidence_pr_rows <base_dir> <head_dir> <out_dir> — writes to out_dir the
# tested[] rows an open ingest PR adds: each head version file's rows minus
# the rows already in the same file at the PR's merge-base (#1327). All three
# are containers-db-shaped trees (tools/<tool>/versions/*.json).
#
# A PR head carries main's rows as of its branch point. Unioning the whole
# tree let a pass row since removed or corrected on main re-assert itself
# from the PR's stale copy for up to the 24h age bound. Only rows the PR
# itself writes are its evidence. A changed row counts as added: the PR is
# asserting it.
#
# A file is written only when it gains a row, so a tool the PR adds nothing
# for has no tools/<tool> in out_dir; _em_published_evidence reads that as
# "no rows from this source". An empty or unparsable file on either side is
# exit 1.
evidence_pr_rows() {
    local base="$1" head="$2" out="$3" f rel prev rows
    if [ ! -d "$base/tools" ] || [ ! -d "$head/tools" ]; then
        command echo "evidence_pr_rows: $base and $head must both hold a tools/ tree" >&2
        return 1
    fi
    command mkdir -p "$out/tools" || return 1
    for f in "$head"/tools/*/versions/*.json; do
        [ -e "$f" ] || continue
        rel="${f#"$head"/}"
        prev="$base/$rel"
        [ -e "$prev" ] || prev=/dev/null
        # jq reads a zero-byte file as no input: an empty base would hand
        # every inherited row back as the PR's, an empty head would vanish.
        if [ ! -s "$f" ] || { [ "$prev" != /dev/null ] && [ ! -s "$prev" ]; }; then
            command echo "evidence_pr_rows: empty $rel in $head or $base" >&2
            return 1
        fi
        rows="$(command jq -c --slurpfile base "$prev" '
            ($base[0].tested // []) as $old
            | {tool, version, tested: [ .tested[]? | select(. as $r | any($old[]; . == $r) | not) ]}
            | select(.tested != [])
        ' "$f")" || {
            command echo "evidence_pr_rows: unreadable $rel in $head or $base" >&2
            return 1
        }
        [ -n "$rows" ] || continue
        command mkdir -p "$out/$(command dirname "$rel")" || return 1
        command printf '%s\n' "$rows" >"$out/$rel" || return 1
    done
}

# evidence_pr_skip <state> <merge_sha> <in_main> — whether an open-listed
# ingest PR's rows still count, from its re-read state, its merge commit
# (`-` when none), and GitHub's compare status of <merge_sha>...<main read>
# (`-` when not asked). Prints `count`, `skip closed`, or `skip landed` (#1446).
#
# refs/pull/N/head survives a close, so a CLOSED PR is skipped. A MERGED one
# is skipped only when its merge commit is in the main read (`ahead`: main is
# past it; `identical`: main is it). `behind`/`diverged` mean it merged after
# the main fetch: its rows are not on that read, so they still count. A MERGED
# PR with no merge commit or an unknown status is exit 1, as is any other
# state: guessing either way would drop or double-count its rows.
evidence_pr_skip() {
    local state="$1" merge="$2" in_main="$3"
    case "$state" in
        OPEN) command echo count ;;
        CLOSED) command echo "skip closed" ;;
        MERGED)
            if [ -z "$merge" ] || [ "$merge" = - ]; then
                command echo "evidence_pr_skip: MERGED with no merge commit" >&2
                return 1
            fi
            case "$in_main" in
                ahead | identical) command echo "skip landed" ;;
                behind | diverged) command echo count ;;
                *)
                    command echo "evidence_pr_skip: unknown compare status '$in_main' for $merge" >&2
                    return 1
                    ;;
            esac
            ;;
        *)
            command echo "evidence_pr_skip: unknown PR state '$state'" >&2
            return 1
            ;;
    esac
}

# evidence_open_prs <now_epoch> [owner] [max_age_hours] — reads
# `gh pr list --json number,headRefName,isCrossRepository,author,createdAt` on
# stdin and prints the numbers of the open ingest PRs whose rows count as
# evidence, one per line. Only same-repo evidence/batch/* branches authored by
# owner (default app/josh-j-hall-ci, how gh names the CI App ingest pushes as):
# a branch name alone can come from any fork. A PR older than max_age_hours
# (default 24) is skipped with a warning; an ingest PR that has not merged by
# then is stuck, and must not hide its cells indefinitely.
evidence_open_prs() {
    local now="$1" owner="${2:-app/josh-j-hall-ci}" max_age="${3:-24}" rows
    # Captured, not piped into the loop: a pipeline's status is its last
    # command's, so a jq failure would read as "no open PRs" without pipefail.
    rows="$(command jq -r --argjson now "$now" --arg owner "$owner" --argjson max "$max_age" '
        .[]
        | select((.headRefName | startswith("evidence/batch/"))
                 and (.isCrossRepository | not)
                 and .author.login == $owner)
        | if ($now - (.createdAt | fromdateiso8601)) > ($max * 3600)
          then "stale \(.number)" else "ok \(.number)" end
    ')" || {
        command echo "evidence_open_prs: unparsable PR listing" >&2
        return 1
    }
    local state n
    while read -r state n; do
        if [ -z "$state" ]; then
            continue
        elif [ "$state" = stale ]; then
            command echo "evidence_open_prs: containers-db#$n open over ${max_age}h; its rows do not count" >&2
        else
            command echo "$n"
        fi
    done <<<"$rows"
}

# _em_tool_cells <catalog_dir> <tool> <project_root> <image_tag> [available]
# — every pending cell for one tool as a JSON array, uncapped, in run order
# (untested before failure retries, oldest version first), each still carrying
# its `retry` flag for the caller to order and strip. Exit 1 on error.
# available is the JSON array of usable tuples; computed when omitted.
_em_tool_cells() {
    local catalog="$1" tool="$2" root="$3" image_tag="$4" available="${5:-}"
    local index="$catalog/tools/$tool/index.json"
    [ -f "$index" ] || {
        command echo "evidence_matrix: no index for $tool at $index" >&2
        return 1
    }
    # A versions/ dir with no version files is a half-vendored tool: fail with
    # a message that says so, not jq choking on the unmatched glob.
    local versions=("$catalog/tools/$tool/versions/"*.json)
    [ -e "${versions[0]}" ] || {
        command echo "evidence_matrix: no version files for $tool in $catalog/tools/$tool/versions" >&2
        return 1
    }

    local cooldown_days="${EVIDENCE_FAIL_COOLDOWN_DAYS:-7}" now="${EVIDENCE_NOW:-}"
    [ -n "$now" ] || now="$(command date +%s)"
    # Digit caps keep the bash arithmetic below in range: an unbounded value
    # would wrap the signed 64-bit product negative and silently disable the
    # cooldown. 6 digits is ~2700 years of cooldown; 12 is epochs to year 33658.
    [[ "$cooldown_days" =~ ^[0-9]{1,6}$ && "$now" =~ ^[0-9]{1,12}$ ]] || {
        command echo "evidence_matrix: EVIDENCE_FAIL_COOLDOWN_DAYS (1-6 digits) and EVIDENCE_NOW (1-12 digits) must be non-negative integers" >&2
        return 1
    }

    if [ -z "$available" ]; then
        available="$(_em_available_tuples_json "$root")" || return 1
    fi

    local evidence
    evidence="$(command mktemp)" || return 1
    _em_published_evidence "$tool" "$evidence" "$((10#$now))" || {
        command rm -f "$evidence"
        return 1
    }

    local plumbing
    plumbing="$(command jq -cn \
        --arg a "$(_em_arch_plumbing amd64)" \
        --arg b "$(_em_arch_plumbing arm64)" \
        '{amd64: ($a | split(" ")), arm64: ($b | split(" "))}')"

    local out rc=0
    out="$(command jq -cs \
        --arg tool "$tool" \
        --arg tag "$image_tag" \
        --argjson available "$available" \
        --argjson plumbing "$plumbing" \
        --argjson now "$((10#$now))" \
        --argjson cooldown "$((10#$cooldown_days * 86400))" \
        --slurpfile evidence "$evidence" \
        --slurpfile index "$index" "$_EM_EVIDENCE_JQ$_EM_SOURCE_BUILD_JQ"'
        def vkey: split(".") | map(tonumber? // 0);
        $evidence[0] as $evidence
        | ($index[0].minimum_recommended // "0") as $floor
        | map(select((.version | vkey) >= ($floor | vkey)))
        # newest patch per X.Y minor
        | group_by(.version | vkey | .[0:2])
        | map(max_by(.version | vkey))
        | sort_by(.version | vkey)
        | [ .[] as $v
            # evidence for this version — from the published source when
            # given, else the vendored tested[]
            | (if $evidence == null then [ $v.tested[]? ] | em_evidence($now)
               else ($evidence[$v.version] // {pass: [], fail: {}}) end) as $ev
            | $v.support_matrix[]?
            | select(.status == "supported" and (.os_version // null) != null)
            | "\(.os)-\(.os_version)-\(.arch)" as $tuple
            | select($available | index($tuple))
            | select($plumbing[.arch])
            # pending: no passing row for this exact tuple, and no failing
            # row inside the cooldown (#1326)
            | select($ev.pass | index($tuple) | not)
            | $ev.fail[$tuple] as $failed_at
            | select($failed_at == null or $failed_at <= $now - $cooldown)
            | . as $row
            | {tool: $tool, version: $v.version, tuple: $tuple, image_tag: $tag,
               arch: .arch, runner: $plumbing[.arch][0], runtime: $plumbing[.arch][1],
               rust_target: $plumbing[.arch][2],
               method_kind: ($v | em_method_kind($row.os; $row.os_version; $row.arch)),
               source_build: ($v | em_source_build($row.os; $row.os_version; $row.arch)),
               retry: ($failed_at != null)} ]
        | unique_by([.version, .tuple])
        # never-tested cells first, stale-failure retries last; oldest
        # version first within each
        | sort_by([.retry, (.version | vkey), .tuple])
    ' "${versions[@]}")" || rc=1
    command rm -f "$evidence"
    [ "$rc" -eq 0 ] || return 1
    command echo "$out"
}

# _em_cap <label> <max_cells> — reads an ordered cell array on stdin and prints
# the first max_cells as the matrix, or returns 3 when the array is empty.
_em_cap() {
    local label="$1" max_cells="$2" cells total
    cells="$(command cat)"
    total="$(command jq 'length' <<<"$cells")" || return 1
    if [ "$total" -eq 0 ]; then
        command echo "evidence_matrix: $label has no pending evidence cells" >&2
        return 3
    fi
    if [ "$total" -gt "$max_cells" ]; then
        command echo "evidence_matrix: $total pending cells for $label; running the first $max_cells this time (untested before failure retries, oldest first)" >&2
    fi
    command jq -c --argjson max "$max_cells" '{include: (map(del(.retry)) | .[0:$max])}' <<<"$cells"
}

# evidence_matrix <catalog_dir> <tool> <project_root> [image_tag] [max_cells]
#
# Prints the matrix JSON on stdout (max_cells defaults to 200, under GitHub's
# 256 cap). Exit status:
#   0  a non-empty matrix was printed
#   1  error (no index, bad catalog, unreadable EVIDENCE_TESTED_SOURCE, or a
#      non-integer EVIDENCE_FAIL_COOLDOWN_DAYS / EVIDENCE_NOW) — nothing printed
#   3  nothing pending — every cell has passing or recently failed evidence;
#      nothing printed. Callers skip the evidence job rather than run an empty
#      matrix.
#
# EVIDENCE_FAIL_COOLDOWN_DAYS (default 7) is how long a failing row keeps its
# cell out of the matrix; 0 retries every failure on the next push.
# EVIDENCE_NOW (epoch seconds, default the current time) pins the clock for tests.
evidence_matrix() {
    local catalog="$1" tool="$2" root="$3" image_tag="${4:-latest}" max_cells="${5:-200}"
    local cells
    cells="$(_em_tool_cells "$catalog" "$tool" "$root" "$image_tag")" || return 1
    _em_cap "$tool" "$max_cells" <<<"$cells"
}

# evidence_pr_legs [source_build_tools] — reads a matrix on stdin and prints
# the PR dry-run sample. A PR dry run validates row shape and the luggage
# install path, not every version (#1593), so it keeps the first
# (highest-priority) cell of each (tool, method_kind, libc) group. Grouping
# per tool, not taking the first cell overall: the merged order breaks ties by
# tool name, so that would always be go and a rust-only install change would
# get no PR coverage (#1341). libc comes from the tuple's OS — alpine is the
# only musl base image.
#
# Source-build cells run for up to 3 hours (node on alpine: ~115 min), so they
# are DROPPED unless their tool is in the space-separated allow-list
# $1, or the list is `*` — see evidence_pr_source_build_scope for how a PR
# earns one. Empty (the default) keeps no source-build cell.
evidence_pr_legs() {
    command jq -c --arg sb "${1:-}" '
        ($sb | split(" ") | map(select(. != ""))) as $allow
        | {include: (.include
            | map(select(.tool as $t | (.method_kind // "") != "source-build"
                         or $sb == "*" or ($allow | index([$t]) != null)))
            | group_by([.tool, (.method_kind // ""),
                        (if (.tuple | startswith("alpine-")) then "musl" else "glibc" end)])
            | map(.[0]))}'
}

# evidence_pr_source_build_scope [catalog_prefix] — reads a PR's changed paths
# on stdin (one per line) and prints which tools may keep source-build cells
# in its PR sample (#1593):
#   `*`              the PR touches luggage's source-build method code, so
#                    every tool's source-build path is under test;
#   `<tool> ...`     the PR touches those tools' vendored catalog entries
#                    (<catalog_prefix>/<tool>/...), sorted and de-duplicated;
#   (empty)          anything else — no source-build cell on this PR.
evidence_pr_source_build_scope() {
    local prefix="${1:-crates/luggage/testdata/catalog/tools}"
    command awk -v prefix="$prefix/" '
        /^crates\/luggage\/src\/installer\/methods\/source_build[^\/]*\.rs$/ { all = 1 }
        index($0, prefix) == 1 {
            rest = substr($0, length(prefix) + 1)
            n = index(rest, "/")
            if (n > 1) tools[substr(rest, 1, n - 1)] = 1
        }
        END {
            if (all) { print "*"; exit }
            out = ""
            for (t in tools) out = out (out == "" ? "" : "\n") t
            if (out != "") print out
        }' | command sort -u | command paste -sd' ' -
}

# evidence_matrix_all <catalog_dir> <project_root> [image_tag] [max_cells]
#
# evidence_matrix for every luggage-managed tool in the catalog — each
# tools/<tool>/ with a versions/ directory (system_package entries have none) —
# merged into one matrix under one max_cells cap (#1341). Same exit statuses:
# 1 if ANY tool errors (a tool must not silently drop out of evidence), 3 only
# when no tool has a pending cell.
#
# Never-tested cells still precede failure retries across the whole set; within
# each group tools are interleaved round-robin (each tool's 1st cell, then each
# 2nd, ...) so one tool's backlog cannot take the whole cap from the others.
# Each tool keeps its own oldest-first order.
evidence_matrix_all() {
    local catalog="$1" root="$2" image_tag="${3:-latest}" max_cells="${4:-200}"
    local dir tool cells ranked="" tools=() available
    # Probe base-image publication once for the whole run, so every tool
    # judges a tuple against the same answer (and the registry is asked once).
    available="$(_em_available_tuples_json "$root")" || return 1
    for dir in "$catalog"/tools/*/versions; do
        [ -d "$dir" ] || continue
        tool="${dir%/versions}"
        tool="${tool##*/}"
        cells="$(_em_tool_cells "$catalog" "$tool" "$root" "$image_tag" "$available")" || return 1
        # rank = position within (tool, retry group), for the interleave.
        # Streamed through stdin, not --argjson: one argv string caps at 128 KiB.
        cells="$(command jq -c '
            group_by(.retry) | map(to_entries | map(.value + {rank: .key})) | add // []
        ' <<<"$cells")" || return 1
        ranked="$ranked$cells"$'\n'
        tools+=("$tool")
    done
    if [ "${#tools[@]}" -eq 0 ]; then
        command echo "evidence_matrix: no tools with a versions/ directory in $catalog" >&2
        return 1
    fi
    # Captured, not piped: without pipefail a jq failure would reach _em_cap
    # as empty input.
    cells="$(command jq -cs 'add | sort_by([.retry, .rank, .tool]) | map(del(.rank))' <<<"$ranked")" || return 1
    _em_cap "${tools[*]}" "$max_cells" <<<"$cells"
}
