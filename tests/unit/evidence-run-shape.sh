#!/usr/bin/env bash
# Unit tests: evidence-run.yml keeps the batched-ingest shape.
#
# Before batching, each evidence cell opened its own containers-db PR and its
# own tracking issue, so one push produced up to 200 PRs (conflicting on
# shared version files) and dozens of duplicate issues, and cells read
# containers-db main, which raced DB changes that needed a matching luggage
# change. These checks fail if any of that comes back.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "evidence-run.yml batched-ingest shape"

WF="$PROJECT_ROOT/.github/workflows/evidence-run.yml"

# _job_block <job> — the YAML of one top-level job (from its key to the next).
_job_block() {
    /usr/bin/awk -v job="$1" '
        $0 ~ "^  " job ":$" { on = 1; print; next }
        on && /^  [a-z_-]+:$/ { exit }
        on { print }
    ' "$WF"
}

test_cells_install_as_the_container_user() {
    # Evidence must take the run-as-user path real containers take
    # (lib/features/rust.sh passes --user): installing as root hid an Alpine
    # post-install PATH bug while every Alpine cell passed (#1165).
    local cell
    cell="$(_job_block evidence | /usr/bin/grep -vE '^[[:space:]]*#')"
    if /usr/bin/grep -qE 'luggage install .*--user runner' <<<"$cell"; then
        assert_true true "luggage install runs with --user runner"
    else
        assert_true false "evidence luggage install must pass --user runner"
    fi
}

test_cells_open_no_prs_or_issues() {
    local cell
    # Comment lines excluded: prose may mention the scripts it no longer runs.
    cell="$(_job_block evidence | /usr/bin/grep -vE '^[[:space:]]*#')"
    if /usr/bin/grep -qE 'ingest-evidence(-batch)?\.sh|gh pr create|open_or_update_tracking_issue|open_run_tracking_issue' <<<"$cell"; then
        assert_true false "the evidence (cell) job must not ingest or file issues; that is the collect job's"
    else
        assert_true true "cells only record and upload"
    fi
}

test_collect_job_batches_into_one_pr() {
    local collect
    collect="$(_job_block collect)"
    assert_contains "$collect" "ingest-evidence-batch.sh" "collect ingests the whole run in one batch"
    assert_contains "$collect" "open_run_tracking_issue" "collect files one issue per run"
    # !cancelled(), not always(): still runs when cells failed or timed out,
    # but not on a run a newer PR push or a close cancelled (#1591).
    assert_contains "$collect" '!cancelled()' "collect runs even when some cells failed"
    if /usr/bin/grep -q '^    if:.*always()' <<<"$collect"; then
        assert_true false "collect must not use always(): it would run on a cancelled (superseded) run"
    else
        assert_true true "collect does not use always()"
    fi
}

test_cell_timeout_comes_from_the_matrix() {
    # #1569: a flat 30 cancelled every source-build cell (node on alpine).
    local evidence setup
    evidence="$(_job_block evidence)"
    setup="$(_job_block setup)"
    assert_contains "$evidence" 'timeout-minutes: ${{ matrix.source_build && 180 || 30 }}' "the cell timeout is per cell, bounded"
    if command grep -qE '^    timeout-minutes: [0-9]+$' <<<"$evidence"; then
        assert_true false "the evidence job must not carry a literal job timeout"
    else
        assert_true true "no literal job timeout on the evidence job"
    fi
    assert_contains "$setup" 'evidence_dispatch_matrix crates/luggage/testdata/catalog "$PWD" "$INPUT_IMAGE_TAG" 200 <<<"$CELLS_JSON") || {' \
        "dispatched cells come from the same library, guarded"
}

test_collect_passes_the_cell_count() {
    local collect setup n
    collect="$(_job_block collect)"
    setup="$(_job_block setup)"
    assert_contains "$setup" 'cells: ${{ steps.gen.outputs.cells }}' "setup exports the cell count"
    assert_contains "$collect" 'EXPECTED_CELLS: ${{ needs.setup.outputs.cells }}' "collect reads it"
    n="$(command grep -c 'ingest-evidence-batch.sh --rows-dir rows' <<<"$collect")"
    assert_equals "2" "$n" "both ingest steps call the batch script"
    assert_equals "$n" "$(command grep -c -- '--expected-cells "$EXPECTED_CELLS" --succeeded-cells "$SUCCEEDED_CELLS"' <<<"$collect")" \
        "every ingest call passes the cell count and the per-cell success count"
    assert_equals "$n" "$(command grep -c 'SUCCEEDED_CELLS: ${{ steps.cells.outputs.succeeded }}' <<<"$collect")" \
        "each ingest step reads the per-cell count, not the aggregate result"
    assert_not_contains "$collect" '${{ needs.evidence.result }}' \
        "the aggregate result (failure if ANY cell fails) does not decide the skip"
    assert_contains "$collect" 'actions/runs/$RUN_ID/attempts/$RUN_ATTEMPT/jobs?per_page=100' \
        "the count reads this run attempt's jobs"
    assert_contains "$collect" 'gh api --paginate' "paginated past 100 cells"
    assert_contains "$collect" 'actions: read' "with the permission the Jobs API needs"
}

test_artifact_name_is_per_cell() {
    # Per-tuple names collided once a tuple had many versions.
    assert_file_contains "$WF" 'name: evidence-row-${{ matrix.tool }}-${{ matrix.version }}-${{ matrix.tuple }}' \
        "artifact name includes tool, version, and tuple"
}

# _annotate_step — the "Annotate fail verdict" step block, comments dropped.
_annotate_step() {
    /usr/bin/awk '
        /- name: Annotate fail verdict/ { on = 1 }
        on && /- name: / && !/Annotate fail verdict/ { exit }
        on { print }
    ' "$WF" | /usr/bin/grep -vE '^[[:space:]]*#'
}

test_fail_cells_are_annotated_without_failing() {
    # A fail cell's job stays green by design; this step is what makes it
    # visible (#1549). It must gate on the fail verdict, pass the class via
    # env (no inline expression in run:), call the tested helper with the
    # coordinates in order, and never be able to skip the row upload.
    local step
    step="$(_annotate_step)"
    assert_contains "$step" "if: steps.verdict.outputs.result == 'fail'" "gated on the fail verdict"
    assert_contains "$step" "continue-on-error: true" "a rejected input cannot drop the row upload"
    assert_contains "$step" 'VERDICT_ERROR_CLASS: ${{ steps.verdict.outputs.error_class }}' \
        "error_class arrives via env"
    assert_contains "$step" 'annotate_fail_verdict fail "$VERDICT_ERROR_CLASS" \' "calls the helper"
    assert_contains "$step" '"$INPUT_TOOL" "$INPUT_TOOL_VERSION" "$INPUT_TUPLE"' \
        "coordinates passed in tool/version/tuple order"
    assert_contains "$step" 'source "$GITHUB_WORKSPACE/bin/lib/evidence-issue.sh"' \
        "the step sources the helper lib"
    # The INPUT_* coordinates are job-level env on the evidence job; without
    # them the helper sees empty strings, rejects them, and annotates nothing.
    local job_env
    job_env="$(_job_block evidence | /usr/bin/grep -vE '^[[:space:]]*#')"
    assert_contains "$job_env" 'INPUT_TOOL: ${{ matrix.tool }}' "evidence job defines INPUT_TOOL"
    assert_contains "$job_env" 'INPUT_TOOL_VERSION: ${{ matrix.version }}' "evidence job defines INPUT_TOOL_VERSION"
    assert_contains "$job_env" 'INPUT_TUPLE: ${{ matrix.tuple }}' "evidence job defines INPUT_TUPLE"
    # Ordering: after the verdict is read, before the row is wrapped/uploaded.
    local verdict_ln annotate_ln wrap_ln
    verdict_ln="$(/usr/bin/grep -n -- '- name: Read evidence verdict' "$WF" | /usr/bin/cut -d: -f1)"
    annotate_ln="$(/usr/bin/grep -n -- '- name: Annotate fail verdict' "$WF" | /usr/bin/cut -d: -f1)"
    wrap_ln="$(/usr/bin/grep -n -- '- name: Wrap row for batch ingest' "$WF" | /usr/bin/cut -d: -f1)"
    if [ -n "$annotate_ln" ] && [ "$verdict_ln" -lt "$annotate_ln" ] && [ "$annotate_ln" -lt "$wrap_ln" ]; then
        assert_true true "annotate runs between verdict and wrap"
    else
        assert_true false "annotate must run after 'Read evidence verdict' and before 'Wrap row' (got $verdict_ln/$annotate_ln/$wrap_ln)"
    fi
}

# _db_sources_run — the executable lines of the "Collect open evidence PRs"
# step's run: block (comments dropped, so prose cannot satisfy a pin).
_db_sources_run() {
    /usr/bin/awk '
        /- name: Collect open evidence PRs/ { on = 1; next }
        on && /- name: / { exit }
        on { print }
    ' "$WF" | /usr/bin/grep -vE '^[[:space:]]*#'
}

# _db_sources_fn — the executable lines of evidence_db_sources, which holds
# the step's logic since #1328 (its behavior is unit-tested in
# tests/unit/bin/lib/evidence-sources.sh; these pins keep its shape).
_db_sources_fn() {
    /usr/bin/awk '/^evidence_db_sources\(\) \{/ { on = 1 } on { print } on && /^\}$/ { exit }' \
        "$PROJECT_ROOT/bin/lib/evidence-sources.sh" | /usr/bin/grep -vE '^[[:space:]]*#'
}

test_open_pr_sources_step_calls_the_lib() {
    # The step is a call, so the fail-closed guards stay where tests reach them.
    local run
    run="$(_db_sources_run)"
    assert_contains "$run" 'source bin/lib/evidence-sources.sh' "the step sources the lib"
    assert_contains "$run" 'SOURCES=$(evidence_db_sources "$PWD/_db" "$PWD" "$(date -u +%s)")' \
        "and resolves its sources through evidence_db_sources"
    assert_not_contains "$run" 'gh pr list' "no inline listing is left in the step"
    # The setup job's checkout is sparse: a lib it sources but does not list
    # is missing on the runner, and the step fails before resolving anything.
    local lib sparse
    sparse="$(/usr/bin/awk '
        /- name: Checkout catalog and base-image tree/ { on = 1; next }
        on && /- name: / { exit }
        on { print }
    ' "$WF")"
    for lib in evidence-sources.sh evidence-matrix.sh evidence-epoch.sh; do
        assert_contains "$sparse" "bin/lib/$lib" "the setup checkout lists bin/lib/$lib"
    done
}

test_open_pr_sources_count_only_added_rows() {
    # #1327: an open PR's whole head tree re-asserted rows main had since
    # revoked; only the rows it adds over its merge-base may count.
    local fn
    fn="$(_db_sources_fn)"
    assert_contains "$fn" 'evidence_pr_rows "$work/_db_pr/$n/base" "$work/_db_pr/$n/head" "$work/_db_pr/$n/rows"' \
        "each PR is reduced to its added rows, base before head"
    assert_contains "$fn" 'sources="$sources:$work/_db_pr/$n/rows"' "the rows tree joins the sources"
    assert_not_contains "$fn" 'sources="$sources:$work/_db_pr/$n/head"' "the head tree itself never joins them"
}

test_open_pr_sources_pin_the_main_read() {
    # Merge-bases and the merged check use the fetched main SHA, not the
    # moving ref, or a PR that merges mid-step lands in neither source.
    local fn
    fn="$(_db_sources_fn)"
    assert_contains "$fn" 'main_sha="$(command git -C "$db" rev-parse HEAD)"' "the main read's SHA is captured"
    assert_contains "$fn" 'compare/$main_sha...$head_sha' "the merge-base is taken against it"
    assert_contains "$fn" 'compare/$merge...$main_sha' "the merged check is too"
    assert_not_contains "$fn" 'compare/main...' "never against live main"
}

test_open_pr_sources_skip_via_the_decision() {
    # The skip rules themselves are evidence_pr_skip's, behavior-tested in
    # tests/unit/bin/lib/evidence-matrix.sh (#1446). Here: the loop asks it,
    # after the head fetch, with the re-read state.
    local fn fetch_line state_line skip_line
    fn="$(_db_sources_fn)"
    assert_contains "$fn" '--json state,mergeCommit' "each PR's state is re-read"
    assert_contains "$fn" 'verdict="$(evidence_pr_skip "$state" "$merge" "$in_main")" || return 1' \
        "the skip decision is evidence_pr_skip's, and its failure is fatal"
    fetch_line="$(/usr/bin/grep -n 'refs/pull/$n/head' <<<"$fn" | /usr/bin/cut -d: -f1)"
    state_line="$(/usr/bin/grep -n 'json state,mergeCommit' <<<"$fn" | /usr/bin/cut -d: -f1)"
    skip_line="$(/usr/bin/grep -n 'evidence_pr_skip "' <<<"$fn" | /usr/bin/cut -d: -f1)"
    assert_true "[ ${fetch_line:-0} -gt 0 ] && [ ${state_line:-0} -gt ${fetch_line:-0} ] && [ ${skip_line:-0} -gt ${state_line:-0} ]" \
        "the state is read after the head fetch, and decided on after that"
}

test_cells_install_from_the_vendored_catalog() {
    local cell
    cell="$(_job_block evidence)"
    assert_contains "$cell" 'crates/luggage/testdata/catalog:/catalog:ro' \
        "cells install against the catalog luggage was built with"
    if /usr/bin/grep -q 'clone.*containers-db' <<<"$cell"; then
        assert_true false "cells must not clone containers-db (races DB changes against luggage)"
    else
        assert_true true "cells do not read containers-db main"
    fi
}

# _concurrency_block — the top-level `concurrency:` block, comments dropped.
_concurrency_block() {
    /usr/bin/awk '
        /^concurrency:$/ { on = 1; next }
        on && /^[^ ]/ { exit }
        on && !/^ *#/ { print }
    ' "$WF"
}

# _concurrency_value <key> — the value of one concurrency key, verbatim.
_concurrency_value() {
    _concurrency_block | /usr/bin/sed -n "s/^  $1: //p"
}

test_pr_runs_cancel_per_pr() {
    # #1591: a PR's dry runs share one group per PR and cancel each other, so
    # a new push drops the old head's run instead of holding a runner.
    assert_equals \
        "evidence-\${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) || startsWith(github.ref, 'refs/tags/') && 'refs/heads/main' || github.ref }}" \
        "$(_concurrency_value group)" \
        "PR runs group per PR number; tags join main's group; everything else groups per ref"
    assert_equals "\${{ github.event_name == 'pull_request' }}" \
        "$(_concurrency_value cancel-in-progress)" \
        "cancel-in-progress is true for pull_request events only"
}

test_waiting_runs_are_kept() {
    # #2110: with the default queue a newer run cancels the one that waits, so
    # a dispatch dropped a full matrix. PR runs must stay `single`: GitHub
    # refuses `max` where cancel-in-progress is true.
    assert_equals "\${{ github.event_name == 'pull_request' && 'single' || 'max' }}" \
        "$(_concurrency_value queue)" "every run that ingests waits its turn"
}

test_dispatch_inputs_reach_the_step() {
    # A mistyped input reads as empty, and the step would then run its one default
    # cell in place of the whole list, green (#2110).
    command -v yq >/dev/null 2>&1 || {
        assert_true false "yq is required to read the inputs"
        return 0
    }
    assert_equals "\${{ inputs.tool }} \${{ inputs.tool_version }} \${{ inputs.tuple }} \${{ inputs.cells }} \${{ inputs.image_tag }} \${{ inputs.dry_run }}" \
        "$(yq -r '.jobs.setup.steps[] | select(.id == "gen") | .env | [.INPUT_TOOL, .INPUT_TOOL_VERSION, .INPUT_TUPLE, .INPUT_CELLS, .INPUT_IMAGE_TAG, .INPUT_DRY_RUN] | join(" ")' "$WF")" \
        "the step reads each input under its own name"
    assert_equals "false" "$(yq -r '.on.workflow_dispatch.inputs.cells.required' "$WF")" "cells is declared, and optional"
    # GitHub refuses a dispatch that sends an input the workflow doesn't declare.
    local sent declared
    sent="$(command sed -n 's/^ *-f \([a-z_]*\)=.*/\1/p' "$PROJECT_ROOT/bin/lib/dispatch-evidence.sh" | command sort)"
    declared="$(yq -r '.on.workflow_dispatch.inputs | keys | .[]' "$WF" | command sort)"
    assert_equals $'cells\ndry_run\nimage_tag' "$sent" "what the dispatch scripts send"
    assert_equals "" "$(command comm -23 <(command echo "$sent") <(command echo "$declared"))" "all of it is declared"
}

test_dispatch_step_executes() {
    # Run the shipped matrix step for both kinds of dispatch (#2110).
    command -v yq >/dev/null 2>&1 || {
        assert_true false "yq is required to extract the matrix step"
        return 0
    }
    local script="$TEST_TEMP_DIR/gen-step.sh" v rc=0
    yq -r '.jobs.setup.steps[] | select(.id == "gen") | .run' "$WF" >"$script"
    v="$(command basename "$(command find "$PROJECT_ROOT/crates/luggage/testdata/catalog/tools/rust/versions" -name '*.json' | command sort -V | command tail -n 1)" .json)"
    _gen_run() {
        : >"$TEST_TEMP_DIR/gen-out"
        (cd "$PROJECT_ROOT" && EVENT=workflow_dispatch INPUT_TOOL=rust INPUT_TOOL_VERSION="$v" \
            INPUT_TUPLE=debian-12-amd64 INPUT_CELLS="$1" INPUT_IMAGE_TAG=latest INPUT_DRY_RUN="$2" \
            GITHUB_OUTPUT="$TEST_TEMP_DIR/gen-out" bash "$script") >/dev/null 2>&1
    }
    _gen_cells() {
        command sed -n 's/^matrix=//p' "$TEST_TEMP_DIR/gen-out" | command jq -r '.include[] | "\(.tuple) \(.runner)"'
        command grep -v '^matrix=' "$TEST_TEMP_DIR/gen-out"
    }
    _gen_run "" true || rc=$?
    assert_equals $'0:debian-12-amd64 ubuntu-26.04\ndry_run=true\ncells=1\nhas_cells=true' "$rc:$(_gen_cells)" \
        "without cells, the three inputs are the one leg"
    _gen_run "[{\"tool\":\"rust\",\"version\":\"$v\",\"tuple\":\"debian-13-arm64\"},{\"tool\":\"rust\",\"version\":\"$v\",\"tuple\":\"alpine-3.24-amd64\"}]" false || rc=$?
    assert_equals $'0:alpine-3.24-amd64 ubuntu-26.04\ndebian-13-arm64 ubuntu-26.04-arm\ndry_run=false\ncells=2\nhas_cells=true' "$rc:$(_gen_cells)" \
        "cells replaces them, one leg each, as a real run"
    _gen_run "nonsense" false || rc=$?
    assert_equals "1:" "$rc:$(command cat "$TEST_TEMP_DIR/gen-out")" "a bad list fails the job with no output"
}

test_main_runs_never_cancel() {
    # push/dispatch runs ingest; cancelling one can leave a half-pushed
    # containers-db branch, so they must stay serialized per ref and never
    # cancel. Only a pull_request-gated expression may enable cancellation.
    local group cancel
    group="$(_concurrency_value group)"
    cancel="$(_concurrency_value cancel-in-progress)"
    # Evaluate both expressions the way Actions does for a non-PR event: the
    # `github.event_name == 'pull_request'` test is false, so `&&` short-
    # circuits and `||` yields the fallback, and cancel-in-progress is false.
    local non_pr_group non_pr_cancel
    non_pr_group="$(/usr/bin/sed -E \
        "s/^evidence-\\$\\{\\{ github\\.event_name == 'pull_request' && [^|]+ \\|\\| (.+) \\}\\}$/evidence-<\\1>/" <<<"$group")"
    # A v* tag run ingests the same pending cells as main (#1593), so it
    # serializes with main rather than racing it in a group of its own.
    assert_equals "evidence-<startsWith(github.ref, 'refs/tags/') && 'refs/heads/main' || github.ref>" "$non_pr_group" \
        "push/dispatch runs group per ref (tags with main), so two ingests serialize"
    # Substitute the PR test with `false` and unwrap `${{ }}`: anything that
    # does not reduce to a bare `false` (a literal true, `!= 'pull_request'`,
    # `... || true`) can cancel a main ingest.
    non_pr_cancel="$(/usr/bin/sed -E \
        -e "s/github\\.event_name == 'pull_request'/false/g" \
        -e 's/^\$\{\{ (.*) \}\}$/\1/' <<<"$cancel")"
    assert_equals false "$non_pr_cancel" \
        "cancel-in-progress evaluates to false for push/dispatch (got: $cancel)"
}

test_pr_sample_is_scoped_and_full_runs_are_real() {
    # #1593: a PR dry run passes its source-build scope into evidence_pr_legs;
    # schedule and tag runs take the push path — the full matrix, not dry.
    local scope gen
    scope="$(_step "Source-build scope (PR changed files)")"
    gen="$(_step "Generate matrix and dry-run flag")"
    assert_contains "$scope" "if: github.event_name == 'pull_request'" \
        "the changed-files step runs on PRs only"
    assert_contains "$scope" 'evidence_pr_source_build_scope <<<"$FILES"' \
        "the PR's changed files go through the tested scope function"
    assert_contains "$scope" 'SCOPE=""' "an unreadable file list fails cheap (no source builds)"
    assert_contains "$gen" 'SOURCE_BUILD_SCOPE: ${{ steps.changed.outputs.scope }}' \
        "the scope reaches the matrix step"
    assert_contains "$gen" 'MATRIX=$(evidence_pr_legs "$SOURCE_BUILD_SCOPE" <<<"$MATRIX")' \
        "the PR sample is cut with the scope"
    assert_contains "$gen" 'if [ "$EVENT" = "pull_request" ]; then
              DRY="true"' "only pull_request forces a dry run"
    assert_equals '30 5 * * *' "$(yq -r '.on.schedule[0].cron' "$WF")" "evidence runs nightly"
    assert_equals 'v*' "$(yq -r '.on.push.tags[0]' "$WF")" "a v* tag runs the full matrix"
}

test_pr_scope_step_executes() {
    # #1593: run the shipped scope step, not just its text. gh is stubbed: a
    # listing yields the scope, a failing listing fails CHEAP to empty.
    command -v yq >/dev/null 2>&1 || {
        assert_true false "yq is required to extract the scope step"
        return 0
    }
    local script bin out rc
    script="$TEST_TEMP_DIR/scope-step.sh"
    bin="$TEST_TEMP_DIR/scope-bin"
    /usr/bin/mkdir -p "$bin"
    yq -r '.jobs.setup.steps[] | select(.name == "Source-build scope (PR changed files)") | .run' "$WF" >"$script"
    if ! [ -s "$script" ] || /usr/bin/grep -qx null "$script"; then
        assert_true false "could not extract the Source-build scope step"
        return 0
    fi
    _scope_run() {
        local gh_body="$1"
        /usr/bin/printf '#!/usr/bin/env bash\n%s\n' "$gh_body" >"$bin/gh"
        /usr/bin/chmod +x "$bin/gh"
        : >"$TEST_TEMP_DIR/scope-out"
        # env -u BASH_ENV: the container's BASH_ENV rebuilds PATH for a
        # non-interactive bash, which would bypass the stub and call real gh.
        (cd "$PROJECT_ROOT" && /usr/bin/env -u BASH_ENV PATH="$bin:$PATH" \
            GITHUB_OUTPUT="$TEST_TEMP_DIR/scope-out" GITHUB_REPOSITORY=o/r PR_NUMBER=7 \
            bash "$script") >/dev/null 2>&1
    }
    rc=0
    _scope_run "/usr/bin/printf '%s\\n' crates/luggage/testdata/catalog/tools/node/index.json bin/lib/evidence-matrix.sh" || rc=$?
    out="$(/usr/bin/cat "$TEST_TEMP_DIR/scope-out")"
    assert_equals "0:scope=node" "$rc:$out" "a node catalog change scopes node's source build"
    rc=0
    _scope_run "/usr/bin/printf '%s\\n' crates/luggage/src/installer/methods/source_build.rs" || rc=$?
    out="$(/usr/bin/cat "$TEST_TEMP_DIR/scope-out")"
    assert_equals "0:scope=*" "$rc:$out" "a source_build.rs change scopes every tool"
    rc=0
    _scope_run "exit 1" || rc=$?
    out="$(/usr/bin/cat "$TEST_TEMP_DIR/scope-out")"
    assert_equals "0:scope=" "$rc:$out" "an unreadable PR file list fails cheap: empty scope, step still passes"
}

test_closed_pr_runs_do_nothing() {
    # A closed/merged PR's run joins the per-PR group only to cancel the
    # in-flight dry run; no job of its own may run.
    local types job block seen=0
    types="$(/usr/bin/awk '
        /^  pull_request:$/ { on = 1; next }
        on && /^  [a-z_]+:$/ { exit }
        on && /^    types:/ { print }
    ' "$WF")"
    assert_contains "$types" 'closed' "pull_request triggers on closed"
    for job in $(/usr/bin/awk '/^jobs:$/ { on = 1; next } on && /^  [a-z_-]+:$/ { sub(/:$/, ""); sub(/^  /, ""); print }' "$WF"); do
        seen=$((seen + 1))
        block="$(_job_block "$job")"
        # A job reached only through `needs: setup` is skipped with setup —
        # unless its `if:` calls a status function, which runs it anyway.
        # The direct guard must be AND-ed in: an `||` anywhere in the `if:`
        # could OR it away (`always() || ...`), so it does not count.
        if { /usr/bin/grep -q "^    if:.*github.event.action != 'closed'" <<<"$block" &&
            ! /usr/bin/grep -q '^    if:.*||' <<<"$block"; } ||
            { /usr/bin/grep -qE '^    needs: (setup|\[setup[],])' <<<"$block" &&
                ! /usr/bin/grep -qE '^    if:.*(always|cancelled|failure|success)\(\)' <<<"$block"; }; then
            assert_true true "job $job is skipped on a closed PR"
        else
            assert_true false "job $job must skip on a closed PR (if: github.event.action != 'closed', or needs setup with no status function)"
        fi
    done
    # Guard against a vacuous pass if the job listing ever matches nothing.
    assert_equals 4 "$seen" "every job (setup, reconcile, evidence, collect) was checked"
    # collect runs under !cancelled(), which overrides a skipped setup, so it
    # must AND the guard in explicitly.
    local collect_if
    collect_if="$(_job_block collect | /usr/bin/grep '^    if:')"
    assert_contains "$collect_if" "&& github.event.action != 'closed' &&" \
        "collect (!cancelled()) ANDs the closed guard explicitly"
}

# _step <name> [file] — one step's block in the evidence job, comments dropped.
_step() {
    /usr/bin/awk -v want="- name: $1" '
        index($0, want) && !on { on = 1; print; next }
        on && /^      - name: / { exit }
        on { print }
    ' "${2:-$WF}" | /usr/bin/grep -vE '^[[:space:]]*#'
}

test_ccache_steps_gate_on_source_build() {
    # Only a source build compiles anything; every other cell must keep the
    # plain docker run with no cache restore/save (#1594).
    local name blk
    for name in "Prepare ccache" "Restore ccache" "Report ccache stats" "Save ccache"; do
        blk="$(_step "$name")"
        if /usr/bin/grep -qE '^ +if: .*matrix\.source_build' <<<"$blk"; then
            assert_true true "$name gates on matrix.source_build"
        else
            assert_true false "$name must gate on matrix.source_build"
        fi
    done
}

test_ccache_save_runs_on_failure() {
    # A timed-out or failed cold build has still filled the cache; saving only
    # on success would make the expensive first run worthless.
    local name
    for name in "Report ccache stats" "Save ccache"; do
        if /usr/bin/grep -qE '^ +if: \$\{\{ always\(\) && ' <<<"$(_step "$name")"; then
            assert_true true "$name runs under always()"
        else
            assert_true false "$name must run under always()"
        fi
    done
}

test_ccache_key_is_per_tool_and_tuple() {
    # Tool + tuple lead the key so restore-keys never cross into another
    # tool's or another tuple's objects, and version comes last so the
    # major / any-version restore-keys are real prefixes of it.
    local prefix='ccache-${{ matrix.tool }}-${{ matrix.tuple }}-'
    local key="key: ${prefix}"'${{ steps.ccache.outputs.major }}-${{ matrix.version }}'
    assert_contains "$(_step "Restore ccache")" "$key" "restore key is tool-tuple-major-version"
    assert_contains "$(_step "Save ccache")" "$key" "save key matches the restore key"
    assert_contains "$(_step "Restore ccache")" "${prefix}"'${{ steps.ccache.outputs.major }}-' \
        "restore falls back to the same major"
    # Cache entries are immutable: a fixed save key would freeze the first
    # (possibly timed-out, partial) cold build's objects for that version
    # forever. The save key must be unique per run.
    local unique='-${{ github.run_id }}-${{ github.run_attempt }}'
    assert_contains "$(_step "Save ccache")" "key: ${key#key: }${unique}" \
        "save key is unique per run and attempt (entries are immutable)"
    # With a run-unique key the exact key never exists, so the FIRST
    # restore-key must be the exact-version prefix, or a warm rerun of the
    # same version would restore a sibling version's objects instead.
    local first
    first="$(_step "Restore ccache" | /usr/bin/awk '/restore-keys:/ { getline; print; exit }')"
    assert_equals "${prefix}"'${{ steps.ccache.outputs.major }}-${{ matrix.version }}-' \
        "${first#"${first%%[![:space:]]*}"}" "first restore-key is the exact-version prefix"
}

test_ccache_major_never_fails_the_cell() {
    # Cache plumbing never decides a verdict: a version with no numeric
    # major falls back to `x` instead of exiting.
    local prep
    prep="$(_step "Prepare ccache")"
    assert_contains "$prep" 'MAJOR=x' "non-numeric versions fall back to major x"
    if /usr/bin/grep -qE '^[[:space:]]+exit [1-9]' <<<"$prep"; then
        assert_true false "Prepare ccache must not exit non-zero"
    else
        assert_true true "Prepare ccache never fails the cell"
    fi
    # Pin the step's regex, then prove that exact pattern on sample versions.
    local re='^([0-9]+)(\.|$)'
    assert_contains "$prep" "=~ ${re} ]]" "major regex is the pinned pattern"
    local v want got
    for v in "22.22.3:22" "7:7" "nightly:x" "v1.2:x"; do
        want="${v#*:}"
        got=x
        if [[ "${v%%:*}" =~ $re ]]; then got="${BASH_REMATCH[1]}"; fi
        assert_equals "$want" "$got" "major of ${v%%:*}"
    done
}

test_ccache_run_wires_the_cache_into_the_container() {
    local run
    run="$(_step "Run luggage install inside the base image")"
    local want
    for want in '"$CCACHE_HOST_DIR:/ccache"' 'CCACHE_DIR=/ccache' 'CCACHE_MAXSIZE=' \
        'CCACHE_BASEDIR=/tmp' 'CCACHE_NOHASHDIR=1' 'CCACHE_COMPILERCHECK=content' \
        'CCACHE_STATS_OUT=/out/ccache-stats.txt' 'evidence-ccache-entry.sh:/usr/local/bin/evidence-ccache-entry:ro' \
        '"${CCACHE_FLAGS[@]}"' '"${CCACHE_WRAP[@]}"' 'if [ -n "$CCACHE_HOST_DIR" ]; then'; do
        assert_contains "$run" "$want" "source-build docker run carries $want"
    done
    # --init lives in CCACHE_FLAGS (source cells only): a bare `sh` as PID 1
    # ignores SIGTERM, so a cancelled build would keep writing the cache
    # while the always() save step archives it.
    local flags
    flags="$(/usr/bin/awk '/CCACHE_FLAGS=\($/ { on = 1; next } on && /^ *\)$/ { exit } on' <<<"$run")"
    assert_contains "$flags" '--init' "source-build cells run under an init that forwards signals"
    # The launcher opt-in belongs to the entry script, set only once ccache is
    # actually installed; the workflow exporting it would break the
    # uncached fallback (luggage would spawn a missing `ccache`).
    if /usr/bin/grep -q 'LUGGAGE_COMPILER_LAUNCHER' <<<"$run"; then
        assert_true false "the docker run must not set LUGGAGE_COMPILER_LAUNCHER itself"
    else
        assert_true true "only the entry script opts luggage into the launcher"
    fi
}

test_ccache_post_steps_never_fail_the_cell() {
    # Stats and save run after the install; if either failed the job, the
    # non-always() "Build evidence row" step would be skipped and a good
    # install would yield no row.
    local name
    for name in "Report ccache stats" "Save ccache"; do
        assert_contains "$(_step "$name")" "continue-on-error: true" \
            "$name cannot skip the evidence row"
    done
}

test_ccache_binary_is_fetched_static_and_verified() {
    # ccache must never be installed into the image under test (its package
    # libs could mask a missing catalog dep). The runner fetches a pinned
    # musl-static release, checks its sha256, and mounts it read-only.
    local fetch run
    fetch="$(_step "Fetch static ccache")"
    assert_contains "$fetch" 'if: ${{ matrix.source_build }}' "fetch runs only for source-build cells"
    assert_contains "$fetch" 'musl-static' "the binary is the static musl build"
    assert_contains "$fetch" 'sha256sum -c -' "the download is checksum-verified"
    # Each arch separately: one valid digest must not vouch for the other.
    local a
    for a in X86_64 AARCH64; do
        if /usr/bin/grep -qE "^ +CCACHE_SHA256_${a}: [0-9a-f]{64}\$" <<<"$fetch"; then
            assert_true true "$a sha256 pin is a full digest"
        else
            assert_true false "$a sha256 pin must be a 64-hex digest"
        fi
    done
    # And each runner arch selects its own digest.
    assert_contains "$fetch" 'amd64) CARCH=x86_64 SUM="$CCACHE_SHA256_X86_64"' "amd64 uses the x86_64 digest"
    assert_contains "$fetch" 'arm64) CARCH=aarch64 SUM="$CCACHE_SHA256_AARCH64"' "arm64 uses the aarch64 digest"
    # Cache plumbing never decides a verdict: the fetch step has no
    # continue-on-error, so it must be unable to fail — no `set -e`, no
    # non-zero exit; every failure branch warns and leaves `bin` empty.
    if /usr/bin/grep -qE '^ +set -[a-z]*e|^ +exit [1-9]|\|\| *exit' <<<"$fetch"; then
        assert_true false "Fetch static ccache must never exit non-zero (no set -e / exit N)"
    else
        assert_true true "Fetch static ccache cannot fail the cell"
    fi
    assert_contains "$fetch" '::warning::could not fetch or verify static ccache' "a failed fetch or checksum only warns"
    run="$(_step "Run luggage install inside the base image")"
    assert_contains "$run" '"$CCACHE_BIN:/opt/evidence-ccache/ccache:ro"' "the static binary is mounted read-only"
    if /usr/bin/grep -qE 'apk add|apt-get install|dnf install' <<<"$run$(/usr/bin/cat "$PROJECT_ROOT/bin/lib/evidence-ccache-entry.sh")"; then
        assert_true false "nothing may install ccache into the image under test"
    else
        assert_true true "no package install of ccache in the cell"
    fi
}

test_ccache_actions_are_sha_pinned() {
    # Repo convention: third-party actions are pinned by commit SHA with a
    # version comment, never a movable tag.
    local name
    for name in "Restore ccache" "Save ccache"; do
        if /usr/bin/grep -qE 'uses: actions/cache/(restore|save)@[0-9a-f]{40} # v[0-9]' <<<"$(_step "$name")"; then
            assert_true true "$name is SHA-pinned"
        else
            assert_true false "$name must pin actions/cache by 40-hex SHA with a # vX comment"
        fi
    done
}

test_ccache_guards_discriminate() {
    # Mutation check on a scratch copy: dropping the source_build gate from
    # Save ccache must make the gate assertion fail.
    local tmp
    tmp="$(/usr/bin/mktemp)"
    /usr/bin/awk '
        /- name: Save ccache/ { on = 1 }
        on && /^        if:/ { print "        if: ${{ always() }}"; on = 0; next }
        { print }
    ' "$WF" >"$tmp"
    if /usr/bin/grep -qE '^ +if: .*matrix\.source_build' <<<"$(_step "Save ccache" "$tmp")"; then
        assert_true false "mutated copy still matched the source_build gate (guard is vacuous)"
    else
        assert_true true "dropping the gate is detected"
    fi
    /usr/bin/rm -f "$tmp"
}

# The whole Save ccache gate, pinned exactly: a substring check would accept
# an `||`-weakened or negated gate that lets PR runs save again (#1612).
SAVE_CCACHE_IF="        if: \${{ always() && matrix.source_build && steps.ccache.outputs.dir != '' && github.event_name != 'pull_request' && github.ref == 'refs/heads/main' }}"

# _save_is_main_only [file] — true when Save ccache's if: is exactly the gate.
_save_is_main_only() {
    [[ "$(_step "Save ccache" "${1:-$WF}" | /usr/bin/grep -E '^ +if: ')" == "$SAVE_CCACHE_IF" ]]
}

test_ccache_save_only_on_main() {
    # PR dry runs must not save: their entries spend the shared 10 GB repo
    # cache budget and evict main's (#1612). They still restore.
    if _save_is_main_only; then
        assert_true true "Save ccache is gated to main, non-PR runs"
    else
        assert_true false "Save ccache if: must be exactly: ${SAVE_CCACHE_IF# *}"
    fi
    # PRs keep restoring: pin the Restore gate exactly, so neither an event/ref
    # gate nor a missing step or if: (empty capture) can slip through.
    assert_equals '        if: ${{ matrix.source_build }}' \
        "$(_step "Restore ccache" | /usr/bin/grep -E '^ +if: ')" \
        "Restore ccache gates only on source_build (PRs still restore)"
}

test_ccache_save_main_gate_discriminates() {
    # Mutation check on a scratch copy: dropping either main-only clause, or
    # OR-ing the main gate away, must make the main-only assertion fail.
    local tmp from to
    tmp="$(/usr/bin/mktemp)"
    while IFS='|' read -r from to; do
        FROM="$from" TO="$to" /usr/bin/awk '
            /- name: Save ccache/ { on = 1 }
            on && /^        if:/ { i = index($0, ENVIRON["FROM"]); if (i) $0 = substr($0, 1, i - 1) ENVIRON["TO"] substr($0, i + length(ENVIRON["FROM"])); on = 0 }
            { print }
        ' "$WF" >"$tmp"
        if /usr/bin/cmp -s "$WF" "$tmp"; then
            assert_true false "mutation did not apply: '$from' -> '$to'"
        elif _save_is_main_only "$tmp"; then
            assert_true false "'$from' -> '$to' still passed (guard is vacuous)"
        else
            assert_true true "'$from' -> '$to' is detected"
        fi
    done <<'MUTATIONS'
 && github.event_name != 'pull_request'|
 && github.ref == 'refs/heads/main'|
 && github.event_name != 'pull_request'| || github.event_name != 'pull_request'
MUTATIONS
    /usr/bin/rm -f "$tmp"
}

run_test test_cells_install_as_the_container_user "cells install as the container user (--user runner)"
run_test test_cells_open_no_prs_or_issues "cells open no PRs or issues"
run_test test_collect_job_batches_into_one_pr "collect job batches into one PR and one issue"
run_test test_artifact_name_is_per_cell "artifact name is per cell"
run_test test_cell_timeout_comes_from_the_matrix "the cell timeout comes from the matrix (#1569)"
run_test test_collect_passes_the_cell_count "collect passes the cell count to ingest (#1569)"
run_test test_fail_cells_are_annotated_without_failing "fail cells are annotated, never failing the upload (#1549)"
run_test test_open_pr_sources_step_calls_the_lib "open-PR sources step calls evidence_db_sources (#1328)"
run_test test_open_pr_sources_count_only_added_rows "open-PR sources count only the rows each PR adds (#1327)"
run_test test_open_pr_sources_pin_the_main_read "open-PR sources take merge-bases against the fetched main"
run_test test_open_pr_sources_skip_via_the_decision "open-PR sources skip through evidence_pr_skip (#1446)"
run_test test_cells_install_from_the_vendored_catalog "cells install from the vendored catalog"
run_test test_pr_runs_cancel_per_pr "PR runs cancel per PR (#1591)"
run_test test_waiting_runs_are_kept "waiting main/dispatch runs are not displaced (#2110)"
run_test test_dispatch_inputs_reach_the_step "dispatch inputs are declared and reach the matrix step (#2110)"
run_test test_dispatch_step_executes "the dispatch matrix step runs for one cell and for a list (#2110)"
run_test test_main_runs_never_cancel "main/dispatch runs never cancel (#1591)"
run_test test_closed_pr_runs_do_nothing "a closed PR run cancels and does nothing (#1591)"
run_test test_pr_sample_is_scoped_and_full_runs_are_real "PR evidence is sampled by scope; nightly and tags run in full (#1593)"
run_test test_pr_scope_step_executes "the PR source-build scope step runs and fails cheap (#1593)"
run_test test_ccache_steps_gate_on_source_build "ccache steps run only for source-build cells (#1594)"
run_test test_ccache_save_runs_on_failure "ccache stats + save run even when the build fails (#1594)"
run_test test_ccache_key_is_per_tool_and_tuple "ccache key is tool-tuple-major-version (#1594)"
run_test test_ccache_major_never_fails_the_cell "a version with no numeric major never fails the cell (#1594)"
run_test test_ccache_run_wires_the_cache_into_the_container "docker run mounts the cache and wraps luggage (#1594)"
run_test test_ccache_post_steps_never_fail_the_cell "ccache stats/save failures never skip the evidence row (#1594)"
run_test test_ccache_binary_is_fetched_static_and_verified "ccache is a verified static binary, never installed in the image (#1594)"
run_test test_ccache_actions_are_sha_pinned "ccache cache actions are SHA-pinned (#1594)"
run_test test_ccache_guards_discriminate "ccache gate assertion catches a dropped gate"
run_test test_ccache_save_only_on_main "ccache saves only on main runs, PRs restore-only (#1612)"
run_test test_ccache_save_main_gate_discriminates "main-only save assertion catches a dropped clause (#1612)"

generate_report
