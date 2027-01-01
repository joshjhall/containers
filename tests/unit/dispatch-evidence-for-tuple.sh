#!/usr/bin/env bash
# Unit tests for bin/dispatch-evidence-for-tuple.sh — the build-base-images
# post-publish step that re-runs evidence when a tuple is rebuilt to a new
# digest (#640).
#
# These tests drive the script against a throwaway git repo (DISPATCH_PROJECT_ROOT)
# and a fake `gh` injected via the script's `GH` override (an absolute path —
# PATH-shadowing is unreliable here because the shell re-initializes PATH from
# the profile on each bash startup). No network or real dispatch happens. The
# fake `gh`'s behavior is controlled by three env knobs that shape the canned
# containers-db version JSON it returns:
#   SIBLING_PRESENT=1 -> `gh api .../contents/...` returns the version JSON
#   SIBLING_PRESENT=0 -> `gh api` fails with a 404 (version absent)
#   SIBLING_PRESENT=error -> `gh api` fails with a 502 (containers-db unreadable)
#   SUPPORTS_TUPLE=1  -> support_matrix claims debian-12-amd64 supported
#   SUPPORTS_TUPLE=0  -> support_matrix claims only debian-13-amd64 (not our tuple)
#   SUPPORTS_TUPLE=<list> -> it claims those tuples
#   REFUSE=1          -> `gh workflow run` is refused with a 403
#   TESTED_DIGEST=<d> -> a passing tested[] row carries digest <d> (empty => no rows)
# The helper calls `gh api ... --jq '.content' | base64 -d`, so the stub emits
# the version JSON base64-encoded (what `--jq '.content'` would print).
# `gh workflow run` records its arguments in $GH_STUB.calls.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"
# shellcheck source=tests/framework/helpers/required-checks.sh
source "$SCRIPT_DIR/../framework/helpers/required-checks.sh"

init_test_framework

test_suite "dispatch-evidence-for-tuple.sh tests"

DISPATCH_SCRIPT="$PROJECT_ROOT/bin/dispatch-evidence-for-tuple.sh"

# A valid-shaped published digest (sha256: + 64 hex). The "newest tested"
# digest in the no-op case is set equal to this; the change case differs.
NEW_DIGEST="sha256:$(command printf 'a%.0s' {1..64})"
OTHER_DIGEST="sha256:$(command printf 'b%.0s' {1..64})"

# Build a throwaway repo with a Dockerfile carrying the luggage-managed ARG.
# Echoes nothing; the repo lives at a deterministic path ($TEST_TEMP_DIR/repo).
make_repo() {
    local REPO_DIR="$TEST_TEMP_DIR/repo"
    command mkdir -p "$REPO_DIR"
    command cat >"$REPO_DIR/Dockerfile" <<'DOCKER'
ARG RUST_VERSION=1.95.0
ARG PYTHON_VERSION=3.13.0
DOCKER
}

# Write a fake `gh` to an absolute path; the script calls it via its `GH`
# override. The fake reads SIBLING_PRESENT / SUPPORTS_TUPLE / TESTED_DIGEST from
# its environment and emits the version JSON base64-encoded for `api`, mirroring
# `gh api ... --jq '.content'` output that the helper then base64-decodes.
install_gh_stub() {
    GH_STUB="$TEST_TEMP_DIR/gh"
    command rm -f "$GH_STUB.calls"
    command cat >"$GH_STUB" <<'STUB'
#!/usr/bin/env bash
if [ "$1" = "api" ]; then
    # The catalog itself, asked after a 404: `hidden` is a repository gh can't see.
    if [[ "$2" == */contents/tools ]]; then
        [ "${SIBLING_PRESENT:-0}" != hidden ] || { echo "gh: Not Found (HTTP 404)" >&2; exit 1; }
        exit 0
    fi
    case "${SIBLING_PRESENT:-0}" in
        1) ;;
        0 | hidden) echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;   # version absent
        empty) echo; exit 0 ;;                              # no content (file over 1 MB)
        garbage) echo '%%%'; exit 0 ;;                      # not base64
        *) echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1 ;; # containers-db unreadable
    esac
    if [ "${SUPPORTS_TUPLE:-1}" = "1" ]; then
        SM='[{"os":"debian","os_version":"12","arch":"amd64","status":"supported"}]'
    elif [ "$SUPPORTS_TUPLE" = "0" ]; then
        SM='[{"os":"debian","os_version":"13","arch":"amd64","status":"supported"}]'
    else
        SM="$(command jq -cn --arg t "$SUPPORTS_TUPLE" '[$t | split(" ")[] | split("-")
            | {os: .[0], os_version: .[1], arch: .[2], status: "supported"}]')"
    fi
    if [ -n "${TESTED_DIGEST:-}" ]; then
        TESTED="[{\"os\":\"debian\",\"os_version\":\"12\",\"arch\":\"amd64\",\"result\":\"pass\",\"image_digest\":\"${TESTED_DIGEST}\",\"tested_at\":\"2026-06-01T00:00:00Z\"}]"
    else
        TESTED='[]'
    fi
    JSON="{\"support_matrix\":${SM},\"tested\":${TESTED}}"
    # Emit base64 (no newlines), as `gh api --jq '.content'` would for the file.
    command printf '%s' "$JSON" | command base64 | command tr -d '\n'
    exit 0
fi
# `workflow run`: record its arguments, one per line, then succeed unless told not to.
command printf '%s\n' "$@" >>"${0}.calls"
[ "${REFUSE:-0}" = "0" ] || { echo "HTTP 403: Resource not accessible by integration" >&2; exit 1; }
STUB
    command chmod +x "$GH_STUB"
}

# What the stub recorded: how many runs were started, and the cells they carried.
runs_started() { command cat "$GH_STUB.calls" 2>/dev/null | command grep -cx 'workflow' || true; }
cells_sent() {
    command sed -n 's/^cells=//p' "$GH_STUB.calls" |
        command jq -r '.[] | "\(.tool) \(.version) \(.tuple)"'
}

# Run the dispatcher against the throwaway repo with the fake gh injected by
# absolute path (GH=) and the catalog-shape knobs forwarded as external-command
# env assignments, all of which reliably reach the script. Prints combined
# stdout+stderr and PROPAGATES the script's exit code (so error-path tests can
# assert on it — `$(run_dispatch ...)` alone would mask it as 0).
# Usage: run_dispatch <present> <supports> <tested_digest> [extra args...]
run_dispatch() {
    local present="$1" supports="$2" tested="$3"
    shift 3
    local out_file="$TEST_TEMP_DIR/dispatch-out.txt" ec=0
    DISPATCH_PROJECT_ROOT="$TEST_TEMP_DIR/repo" \
        GH="$GH_STUB" \
        SIBLING_PRESENT="$present" \
        SUPPORTS_TUPLE="$supports" \
        TESTED_DIGEST="$tested" \
        "$DISPATCH_SCRIPT" --tuple debian-12-amd64 --digest "$NEW_DIGEST" "$@" \
        >"$out_file" 2>&1 || ec=$?
    command cat "$out_file"
    return "$ec"
}

# Run the dispatcher with raw argv (no implicit --tuple/--digest), for testing
# the input-validation guards. Same exit-code propagation as run_dispatch.
# Usage: run_dispatch_raw [args...]
run_dispatch_raw() {
    local out_file="$TEST_TEMP_DIR/dispatch-out.txt" ec=0
    DISPATCH_PROJECT_ROOT="$TEST_TEMP_DIR/repo" \
        GH="$GH_STUB" \
        SIBLING_PRESENT=1 \
        SUPPORTS_TUPLE=1 \
        TESTED_DIGEST="" \
        "$DISPATCH_SCRIPT" "$@" \
        >"$out_file" 2>&1 || ec=$?
    command cat "$out_file"
    return "$ec"
}

test_dispatches_on_digest_change() {
    install_gh_stub
    make_repo
    local out
    out="$(run_dispatch 1 1 "$OTHER_DIGEST" --dry-run)"
    assert_contains "$out" "PLAN dispatch rust 1.95.0" "a newer digest than the tested row should plan a dispatch"
    assert_contains "$out" "digest=${NEW_DIGEST}" "plan should carry the new digest"
}

test_dispatches_when_never_tested() {
    install_gh_stub
    make_repo
    local out
    # Empty tested[] — the real testdata catalog ships tested:[], so this is the
    # common first-evidence case and must dispatch.
    out="$(run_dispatch 1 1 "" --dry-run)"
    assert_contains "$out" "PLAN dispatch rust 1.95.0" "no prior evidence should plan a dispatch"
}

test_noop_when_digest_matches_newest() {
    install_gh_stub
    make_repo
    local out
    out="$(run_dispatch 1 1 "$NEW_DIGEST" --dry-run)"
    assert_contains "$out" "no-op:" "matching newest tested digest should be a no-op"
    assert_not_contains "$out" "PLAN dispatch" "must not dispatch when the digest is unchanged"
}

test_defers_when_sibling_absent() {
    install_gh_stub
    make_repo
    local out
    out="$(run_dispatch 0 1 "$OTHER_DIGEST" --dry-run)"
    assert_contains "$out" "PLAN defer rust 1.95.0" "absent sibling version should defer"
    assert_not_contains "$out" "PLAN dispatch" "must not dispatch when sibling lacks the version"
}

test_skips_unclaimed_tuple() {
    install_gh_stub
    make_repo
    local out
    # support_matrix claims only debian-13 — our debian-12 rebuild is not claimed.
    out="$(run_dispatch 1 0 "$OTHER_DIGEST" --dry-run)"
    assert_contains "$out" "skip: rust@1.95.0 does not claim debian-12-amd64" "unclaimed tuple should skip"
    assert_not_contains "$out" "PLAN dispatch" "must not dispatch a tuple the tool doesn't claim"
}

test_real_run_reaches_dispatch() {
    install_gh_stub
    make_repo
    local out
    # Non-dry-run, digest changed, sibling present: reaches dispatch_cells;
    # the stub's `gh workflow run` succeeds and the script reports the dispatch.
    out="$(run_dispatch 1 1 "$OTHER_DIGEST")"
    assert_contains "$out" "dispatching evidence for rust@1.95.0 on debian-12-amd64" "non-dry-run with a changed digest dispatches"
    assert_contains "$out" "1 cell(s) in one run" "summary should count the cell"
    assert_equals "workflow
run
evidence-run.yml
--repo
joshjhall/containers
-f
cells=[{\"tool\":\"rust\",\"version\":\"1.95.0\",\"tuple\":\"debian-12-amd64\"}]
-f
image_tag=latest
-f
dry_run=false" "$(command cat "$GH_STUB.calls")" "a real ingest of exactly that cell"
}

test_warns_when_arg_missing() {
    install_gh_stub
    # Dockerfile without the RUST_VERSION ARG — arg_value returns empty.
    local REPO_DIR="$TEST_TEMP_DIR/repo"
    command mkdir -p "$REPO_DIR"
    command cat >"$REPO_DIR/Dockerfile" <<'DOCKER'
ARG PYTHON_VERSION=3.13.0
DOCKER
    local out
    out="$(run_dispatch 1 1 "$OTHER_DIGEST" --dry-run)"
    assert_contains "$out" "warning: no value for RUST_VERSION" "missing ARG should warn"
    assert_not_contains "$out" "PLAN dispatch" "missing ARG should not dispatch"
}

test_errors_on_missing_digest() {
    install_gh_stub
    make_repo
    local out ec=0
    out="$(run_dispatch_raw --tuple debian-12-amd64)" || ec=$?
    assert_equals "2" "$ec" "missing --digest should exit 2"
    assert_contains "$out" "--tuple and --digest are required" "should explain the missing arg"
}

test_errors_on_malformed_digest() {
    install_gh_stub
    make_repo
    local out ec=0
    out="$(run_dispatch_raw --tuple debian-12-amd64 --digest notasha256)" || ec=$?
    assert_equals "2" "$ec" "malformed digest should exit 2"
    assert_contains "$out" "not a sha256" "should explain the bad digest"
}

test_errors_on_bad_tuple_shape() {
    install_gh_stub
    make_repo
    local out ec=0
    # Two parts (missing arch) — must not split into exactly three.
    out="$(run_dispatch_raw --tuple debian-12 --digest "$NEW_DIGEST")" || ec=$?
    assert_equals "2" "$ec" "two-part tuple should exit 2"
    assert_contains "$out" "unexpected shape" "should explain the bad tuple"
}

test_newline_in_tuple_is_refused_and_quoted() {
    install_gh_stub
    make_repo
    local out ec=0
    # Three parts, so only the character check can refuse it.
    out="$(run_dispatch_raw --tuple $'debian-12-amd64\n::notice::x' --digest "$NEW_DIGEST")" || ec=$?
    assert_equals "2" "$ec" "a tuple with a newline exits 2"
    assert_equals "" "$(command grep '^::notice' <<<"$out")" "and cannot print a workflow command"
}

# The 18 supported tuples, from the tree that build-base-images.yml mirrors.
all_tuples() {
    command find "$PROJECT_ROOT/base-images" -mindepth 4 -maxdepth 4 -name Dockerfile |
        command sed -E 's#.*/([^/]+)/([^/]+)/([^/]+)/Dockerfile$#\1-\2-\3#' | command sort
}

# digests_dir <digest> <tuple>... stages what the build hands over; prints the dir.
digests_dir() {
    local dir="$TEST_TEMP_DIR/digests" digest="$1" tuple
    shift
    command rm -rf "$dir"
    command mkdir -p "$dir"
    for tuple in "$@"; do command printf '%s\n' "$digest" >"$dir/$tuple"; done
    command printf '%s' "$dir"
}

# run_dir <present> <supported tuples> <dir> [args...] runs a whole rebuild.
run_dir() {
    local present="$1" supports="$2" dir="$3" ec=0
    shift 3
    DISPATCH_PROJECT_ROOT="$TEST_TEMP_DIR/repo" GH="$GH_STUB" REFUSE="${REFUSE:-0}" \
        SIBLING_PRESENT="$present" SUPPORTS_TUPLE="$supports" TESTED_DIGEST="$NEW_DIGEST" \
        "$DISPATCH_SCRIPT" --digests-dir "$dir" "$@" >"$TEST_TEMP_DIR/dispatch-out.txt" 2>&1 || ec=$?
    command cat "$TEST_TEMP_DIR/dispatch-out.txt"
    return "$ec"
}

test_full_rebuild_is_one_run() {
    install_gh_stub
    make_repo
    local tuples
    tuples="$(all_tuples)"
    assert_equals "18" "$(command wc -l <<<"$tuples" | command tr -d ' ')" "the fixture is the whole supported set"
    # shellcheck disable=SC2086 # one argument per tuple
    run_dir 1 "${tuples//$'\n'/ }" "$(digests_dir "$OTHER_DIGEST" $tuples)" >/dev/null
    assert_equals "1" "$(runs_started)" "a rebuild of all 18 tuples starts one run (#2110)"
    assert_equals "$(command sed 's/^/rust 1.95.0 /' <<<"$tuples")" "$(cells_sent | command sort)" "with a cell for each"
}

test_rebuild_sends_only_changed_claimed_tuples() {
    install_gh_stub
    make_repo
    local dir
    dir="$(digests_dir "$OTHER_DIGEST" debian-13-amd64 rhel-10-arm64)"
    command printf '%s\n' "$NEW_DIGEST" >"$dir/debian-12-amd64" # already tested
    run_dir 1 "debian-12-amd64 debian-13-amd64" "$dir" >/dev/null
    assert_equals "rust 1.95.0 debian-13-amd64" "$(cells_sent)" "unchanged and unclaimed tuples are left out"
}

test_dry_run_starts_nothing() {
    install_gh_stub
    make_repo
    local out
    out="$(run_dir 1 debian-13-amd64 "$(digests_dir "$OTHER_DIGEST" debian-13-amd64)" --dry-run)"
    assert_contains "$out" "1 cell(s) in one run" "there was a cell to send"
    assert_equals "0" "$(runs_started)" "--dry-run starts no run"
}

test_image_tag_is_sent() {
    install_gh_stub
    make_repo
    run_dir 1 debian-13-amd64 "$(digests_dir "$OTHER_DIGEST" debian-13-amd64)" --image-tag v9 >/dev/null
    assert_equals "image_tag=v9" "$(command grep '^image_tag=' "$GH_STUB.calls")" "--image-tag reaches the run"
}

test_nothing_changed_starts_no_run() {
    install_gh_stub
    make_repo
    local out ec=0
    out="$(run_dir 1 debian-12-amd64 "$(digests_dir "$NEW_DIGEST" debian-12-amd64)")" || ec=$?
    assert_equals "0:0" "$ec:$(runs_started)" "an identical rebuild starts nothing"
}

test_refused_dispatch_fails() {
    install_gh_stub
    make_repo
    local out ec=0
    out="$(REFUSE=1 run_dir 1 debian-13-amd64 "$(digests_dir "$OTHER_DIGEST" debian-13-amd64)")" || ec=$?
    assert_equals "1" "$ec" "a refused dispatch exits 1"
    assert_contains "$out" "::error::could not start the evidence run; no evidence for: rust@1.95.0 on debian-13-amd64" \
        "and names the cells it lost"
    assert_not_contains "$out" "dispatch complete" "and does not report success"
}

test_unreadable_catalog_is_not_a_deferral() {
    install_gh_stub
    make_repo
    local out ec=0
    out="$(run_dir error debian-13-amd64 "$(digests_dir "$OTHER_DIGEST" debian-13-amd64)")" || ec=$?
    assert_equals "1:0" "$ec:$(runs_started)" "a 502 fails instead of skipping every tuple"
    assert_contains "$out" "HTTP 502" "with the cause"
    assert_not_contains "$out" "deferred" "it is not reported as a deferral"
    local kind
    for kind in empty garbage; do
        ec=0
        out="$(run_dir "$kind" debian-13-amd64 "$(digests_dir "$OTHER_DIGEST" debian-13-amd64)")" || ec=$?
        assert_equals "1:0" "$ec:$(runs_started)" "unusable content fails, never 'not claimed' ($kind)"
        assert_contains "$out" "::error::rust@1.95.0 in joshjhall/containers-db is empty or not valid JSON" "and names the version ($kind)"
    done
    ec=0
    out="$(run_dir 0 debian-13-amd64 "$(digests_dir "$OTHER_DIGEST" debian-13-amd64)")" || ec=$?
    assert_equals "0" "$ec" "a 404 for the version alone still defers cleanly"
    assert_contains "$out" "evidence deferred" "and says so"
    ec=0
    out="$(run_dir hidden debian-13-amd64 "$(digests_dir "$OTHER_DIGEST" debian-13-amd64)")" || ec=$?
    assert_equals "1:0" "$ec:$(runs_started)" "a 404 for the whole catalog is an access problem"
    assert_not_contains "$out" "deferred" "it is not reported as a deferral either"
}

test_bad_digest_file_does_not_hold_back_the_rest() {
    install_gh_stub
    make_repo
    local out ec=0 dir
    dir="$(digests_dir "$OTHER_DIGEST" debian-13-amd64)"
    command printf 'garbage\n::notice::injected\n' >"$dir/debian-12-amd64"
    out="$(run_dir 1 "debian-12-amd64 debian-13-amd64" "$dir")" || ec=$?
    assert_equals "1" "$ec" "the bad digest shows on the job"
    assert_contains "$out" "digest of debian-12-amd64 is not a sha256" "and is named"
    assert_equals "0" "$(command grep -c '^::notice' <<<"$out" || true)" "its content cannot start a workflow command"
    assert_equals "rust 1.95.0 debian-13-amd64" "$(cells_sent)" "the good tuple is still dispatched"
}

test_only_bad_digests_fails() {
    install_gh_stub
    make_repo
    local out ec=0
    out="$(run_dir 1 debian-13-amd64 "$(digests_dir garbage debian-13-amd64)")" || ec=$?
    assert_equals "1:0" "$ec:$(runs_started)" "a fully broken hand-off fails"
    assert_contains "$out" "is not a sha256" "with the cause"
    assert_not_contains "$out" "no published digests" "it is not 'nothing was published'"
}

test_no_digests_warns() {
    install_gh_stub
    make_repo
    local out ec=0
    # download-artifact creates no directory when nothing matched.
    out="$(run_dir 1 debian-13-amd64 "$TEST_TEMP_DIR/absent")" || ec=$?
    assert_equals "0:0" "$ec:$(runs_started)" "nothing published is not an error"
    assert_contains "$out" "::warning::no published digests" "but it is visible"
}

test_dir_and_tuple_are_exclusive() {
    install_gh_stub
    make_repo
    local ec=0
    run_dispatch_raw --digests-dir "$TEST_TEMP_DIR" --tuple debian-12-amd64 --digest "$NEW_DIGEST" >/dev/null || ec=$?
    assert_equals "2" "$ec" "--digests-dir with --tuple is a usage error"
}

# The workflow side (#2109): the build only records digests, and a job of its own
# holds the one permission that starts workflows.
test_workflow_dispatches_from_its_own_job() {
    require_yq || return 0
    local wf="${BASE_IMAGES_WORKFLOW:-$PROJECT_ROOT/.github/workflows/build-base-images.yml}" out
    out="$(run_yq '[.jobs | to_entries[] | select(.value.permissions.actions == "write") | .key] | join(" ")' "$wf")" || out="FAILED"
    assert_equals "evidence" "$out" "only the evidence job may start workflows"
    out="$(run_yq '.jobs.evidence | .needs + "|" + .if' "$wf")" || out="FAILED"
    assert_equals "build|\${{ !cancelled() && github.event_name != 'pull_request' }}" "$out" \
        "it runs after the build, even if one tuple failed, and never on a pull request"
    out="$(run_yq '.jobs.build.steps[] | select(.id == "record") | .if' "$wf")" || out="FAILED"
    assert_contains "$out" "success() && steps.gate.outputs.publish == 'true'" "only a published, signed image is recorded"

    out="$(run_yq '.jobs.evidence.steps | (.[0].uses | sub("@.*", "")) + "|" + .[-1].env.GH_TOKEN' "$wf")" || out="FAILED"
    assert_equals "actions/checkout|\${{ secrets.GITHUB_TOKEN }}" "$out" "it has the script, and the token that permission is for"

    # The hand-off: what the build uploads is what the job downloads.
    out="$(run_yq '.jobs.build.steps[] | select(.name == "Upload the published digest") | .if + "|" + .with.name + "|" + .with.path + "|" + (.with.overwrite | tostring)' "$wf")" || out="FAILED"
    assert_equals "success() && steps.record.outcome == 'success'|digest-\${{ matrix.distro }}-\${{ matrix.distro_version }}-\${{ matrix.arch }}|\${{ runner.temp }}/digest/|true" "$out" \
        "each tuple uploads the directory it recorded in, under its own name"
    out="$(run_yq '.jobs.evidence.steps[] | select(.uses == "actions/download-artifact*") | .with | .pattern + "|" + .path + "|" + (.["merge-multiple"] | tostring)' "$wf")" || out="FAILED"
    assert_equals "digest-*|$(run_yq '.jobs.evidence.steps[-1].env.DIGESTS' "$wf")|true" "$out" \
        "the job downloads all of them, flat, into the directory it reads"

    assert_equals "false" "$(run_yq '[.jobs.evidence, .jobs.evidence.steps[]] | map(has("continue-on-error")) | any' "$wf")" \
        "a refused dispatch is not hidden (#2110)"

    # Run both halves: what the build records is what the script reads.
    local dir="$TEST_TEMP_DIR/wf" body record ec=0
    install_gh_stub
    make_repo
    command mkdir -p "$dir"
    record="$(run_yq '.jobs.build.steps[] | select(.id == "record") | .run' "$wf")" || record="exit 99"
    body="$(run_yq '.jobs.evidence.steps[-1].run' "$wf")" || body="exit 99"
    RUNNER_TEMP="$dir" DISTRO=alpine DISTRO_VERSION=3.24 ARCH=arm64 DIGEST="$OTHER_DIGEST" command bash -ec "$record"
    RUNNER_TEMP="$dir" DISTRO=debian DISTRO_VERSION=13 ARCH=amd64 DIGEST="$OTHER_DIGEST" command bash -ec "$record"
    _run_step() {
        (cd "$PROJECT_ROOT" && DIGESTS="$dir/digest" DISPATCH_PROJECT_ROOT="$TEST_TEMP_DIR/repo" GH="$GH_STUB" REFUSE="$1" \
            SIBLING_PRESENT=1 SUPPORTS_TUPLE="alpine-3.24-arm64 debian-13-amd64" command bash -ec "$body") >/dev/null 2>&1
    }
    _run_step 1 || ec=$?
    assert_equals "1" "$ec" "a refused dispatch fails the step"
    command rm -f "$GH_STUB.calls"
    _run_step 0
    assert_equals "1" "$(runs_started)" "the workflow starts one run"
    assert_equals "rust 1.95.0 alpine-3.24-arm64
rust 1.95.0 debian-13-amd64" "$(cells_sent)" "for every tuple the build recorded"
}

run_test test_dispatches_on_digest_change "dispatches when the new digest differs from the newest tested row"
run_test test_dispatches_when_never_tested "dispatches when there is no prior evidence"
run_test test_noop_when_digest_matches_newest "no-op when the new digest matches the newest tested row"
run_test test_defers_when_sibling_absent "defers when the sibling catalog lacks the version"
run_test test_skips_unclaimed_tuple "skips a tool that does not claim the rebuilt tuple"
run_test test_real_run_reaches_dispatch "non-dry-run reaches dispatch for a changed digest"
run_test test_warns_when_arg_missing "warns and skips when the Dockerfile lacks the tool's ARG"
run_test test_errors_on_missing_digest "exits 2 when --digest is absent"
run_test test_errors_on_malformed_digest "exits 2 when --digest is malformed"
run_test test_errors_on_bad_tuple_shape "exits 2 when --tuple is not three parts"
run_test test_newline_in_tuple_is_refused_and_quoted "a newline in --tuple is refused and printed quoted"
run_test test_full_rebuild_is_one_run "a full rebuild starts one run with every tuple (#2110)"
run_test test_rebuild_sends_only_changed_claimed_tuples "only changed, claimed tuples are sent"
run_test test_dry_run_starts_nothing "--dry-run starts no evidence run"
run_test test_image_tag_is_sent "--image-tag reaches the evidence run"
run_test test_nothing_changed_starts_no_run "an identical rebuild starts no run"
run_test test_refused_dispatch_fails "a refused dispatch exits 1 and names the cells"
run_test test_unreadable_catalog_is_not_a_deferral "only a 404 defers; other read errors fail"
run_test test_bad_digest_file_does_not_hold_back_the_rest "a bad digest file fails without holding back the rest"
run_test test_only_bad_digests_fails "only malformed digests fails"
run_test test_no_digests_warns "no published digests warns"
run_test test_dir_and_tuple_are_exclusive "--digests-dir excludes --tuple"
run_test test_workflow_dispatches_from_its_own_job "the workflow dispatches from a job of its own"

generate_report
