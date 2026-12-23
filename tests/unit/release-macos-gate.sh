#!/usr/bin/env bash
# Unit tests for what macOS gates in .github/workflows/ci.yml (#2075).
#
#   - On a branch push or dispatch, the image builds never wait for macOS, but
#     the `Rust Tests` check still fails without it.
#   - On a `v*` tag, no release image is pushed and no GitHub Release is created
#     unless the macOS tests passed.
#
# The tag path can't be tried before a real release, so it is simulated here
# from the shipped files: the detector script runs for real, its answer decides
# where macOS runs, the shipped rollup step runs on the results, and the
# shipped `needs` and `if:` of build and both release jobs are evaluated.
#
# Run via: ./tests/run_unit_tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/framework.sh
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "Release waits for macOS, image builds do not"

# shellcheck source=tests/framework/helpers/required-checks.sh
source "$SCRIPT_DIR/../framework/helpers/required-checks.sh"

# Overridable so a mutation check can point the suite at scratch copies.
WORKFLOW_DIR="${WORKFLOW_DIR:-$PROJECT_ROOT/.github/workflows}"
MATRIX_SCRIPT="${MATRIX_SCRIPT:-$PROJECT_ROOT/bin/rust-test-matrix.sh}"
CI_WORKFLOW="$WORKFLOW_DIR/ci.yml"
BINARIES_WORKFLOW="$WORKFLOW_DIR/release-binaries.yml"

# --- a small model of GitHub's job scheduling --------------------------------

# Results of the simulated jobs, by job id.
declare -A RESULT=()

# _needs FILE JOB: the job ids it needs, one per line (scalar or list).
_needs() {
    run_yq "[.jobs[\"$2\"].needs] | flatten | .[]" "$1"
}

# _ancestors_succeeded JOB: GitHub's implicit success(). False when any job in
# the whole chain above JOB failed, was cancelled, or was SKIPPED.
_ancestors_succeeded() {
    local need needs
    needs="$(_needs "$CI_WORKFLOW" "$1")" || return 2
    while IFS= read -r need; do
        { [ -n "$need" ] && [ "$need" != "null" ]; } || continue
        [ "${RESULT[$need]:-missing}" = "success" ] || return 1
        _ancestors_succeeded "$need" || return $?
    done <<<"$needs"
}

# _eval_if EXPR EVENT REF PUBLISH: evaluate an `if:` made of terms joined by &&.
# 0 = true, 1 = false, 2 = a term this model doesn't know. Unknown is never
# guessed: a rewritten condition has to be modelled here before it can pass.
_eval_if() {
    local expr event="$2" ref="$3" publish="$4" term verdict=0 alt hit
    expr="$(/usr/bin/tr '\n' ' ' <<<"$1")"
    while IFS= read -r term; do
        term="$(/usr/bin/sed -E 's/^ +//; s/ +$//' <<<"$term")"
        if [[ "$term" == '!cancelled()' ]]; then
            continue # the simulated run itself is never cancelled
        elif [[ "$term" == "inputs.publish" ]]; then
            [ "$publish" = "true" ] || verdict=1
        elif [[ "$term" =~ ^startsWith\(github\.ref,\ \'([^\']+)\'\)$ ]]; then
            [[ "$ref" == "${BASH_REMATCH[1]}"* ]] || verdict=1
        elif [[ "$term" =~ ^needs\.([a-z-]+)\.result\ ==\ \'([a-z]+)\'$ ]]; then
            [ "${RESULT[${BASH_REMATCH[1]}]:-missing}" = "${BASH_REMATCH[2]}" ] || verdict=1
        elif [[ "$term" =~ ^github\.event_name\ ==\ \'[a-z_]+\'(\ \|\|\ github\.event_name\ ==\ \'[a-z_]+\')*$ ]]; then
            hit=1
            while IFS= read -r alt; do
                [ "$alt" = "'$event'" ] && hit=0
            done < <(/usr/bin/grep -oE "'[a-z_]+'" <<<"$term")
            [ "$hit" -eq 0 ] || verdict=1
        else
            /usr/bin/echo "  condition term not modelled: $term" >&2
            return 2
        fi
    done < <(/usr/bin/sed 's/&&/\n/g' <<<"$expr")
    return "$verdict"
}

# _runs JOB EVENT REF: would ci.yml start JOB, given RESULT?
_runs() {
    local cond
    cond="$(run_yq ".jobs[\"$1\"].if // \"\"" "$CI_WORKFLOW")" || return 2
    # Without a status function, GitHub ANDs in success().
    if ! [[ "$cond" =~ (cancelled|always|failure|success)\(\) ]]; then
        _ancestors_succeeded "$1" || return $?
    fi
    _eval_if "$cond" "$2" "$3" ""
}

# _simulate EVENT REF MACOS_OUTCOME OTHER_OUTCOME BUILD_OUTCOME BINARIES_OUTCOME
# Prints "build=… rust-tests=… binaries=… release=…". Each is success, failure,
# cancelled, skipped, or ERROR when the model can't tell.
_simulate() {
    local event="$1" ref="$2" macos="$3" other="$4" build="$5" binaries="$6"
    local out run matrix separate rc
    RESULT=(["test"]=success ["rust-changes"]=success)

    out="$(bash "$MATRIX_SCRIPT" "$event" main "$ref" 2>/dev/null)" || {
        /usr/bin/echo "detector failed"
        return 0
    }
    run="$(/usr/bin/sed -n 's/^run=//p' <<<"$out")"
    matrix="$(/usr/bin/sed -n 's/^matrix=//p' <<<"$out")"
    separate="$(/usr/bin/sed -n 's/^macos_separate=//p' <<<"$out")"

    # A matrix job's result is its worst leg.
    RESULT["rust-test"]="$other"
    if [[ "$matrix" == *macos-* ]] && [ "$other" = "success" ]; then
        RESULT["rust-test"]="$macos"
    fi
    RESULT["rust-test-macos"]=skipped
    [ "$separate" != "true" ] || RESULT["rust-test-macos"]="$macos"

    rc=0
    DETECT_RESULT=success TEST_RESULT="${RESULT["rust-test"]}" RUN="$run" MATRIX="$matrix" \
        MACOS_SEPARATE="$separate" MACOS_RESULT="${RESULT["rust-test-macos"]}" \
        bash "$TEST_TEMP_DIR/rollup.sh" >/dev/null 2>&1 || rc=$?
    RESULT["rust-test-result"]=success
    [ "$rc" -eq 0 ] || RESULT["rust-test-result"]=failure

    local job outcome
    # Dependency order: each verdict feeds the next.
    for job in build release-binaries release; do
        case "$job" in
            build) outcome="$build" ;;
            release-binaries) outcome="$binaries" ;;
            release) outcome=success ;;
        esac
        rc=0
        _runs "$job" "$event" "$ref" || rc=$?
        case "$rc" in
            0) RESULT["$job"]="$outcome" ;;
            1) RESULT["$job"]=skipped ;;
            *) RESULT["$job"]=ERROR ;;
        esac
    done
    /usr/bin/echo "build=${RESULT["build"]} rust-tests=${RESULT["rust-test-result"]} binaries=${RESULT["release-binaries"]} release=${RESULT["release"]}"
}

_extract_rollup() {
    run_yq '.jobs["rust-test-result"].steps[] | select(.name == "Summarize") | .run' \
        "$CI_WORKFLOW" >"$TEST_TEMP_DIR/rollup.sh" || return 1
    [ -s "$TEST_TEMP_DIR/rollup.sh" ] && ! /usr/bin/grep -qx 'null' "$TEST_TEMP_DIR/rollup.sh"
}

_check_scenarios() {
    local label="$1" row ev ref mac other build bins want why got violations=0
    shift
    if ! _extract_rollup; then
        assert_true false "could not extract rust-test-result's 'Summarize' step from ci.yml"
        return 0
    fi
    for row in "$@"; do
        IFS='|' read -r ev ref mac other build bins want why <<<"$row"
        got="$(_simulate "$ev" "$ref" "$mac" "$other" "$build" "$bins")"
        if [ "$got" != "$want" ]; then
            /usr/bin/echo "  $ev $ref macOS=$mac Linux/Windows=$other: $why"
            /usr/bin/echo "    expected $want"
            /usr/bin/echo "    got      $got"
            violations=$((violations + 1))
        fi
    done
    assert_equals 0 "$violations" "$label ($# scenarios)"
}

# event | ref | macOS | Linux/Windows | image build | binaries | expected | why
test_tag_scenarios() {
    require_yq || return 0
    local tag=refs/tags/v4.23.5
    local none="build=skipped rust-tests=failure binaries=skipped release=skipped"
    _check_scenarios "a v* tag publishes only after macOS passed" \
        "push|$tag|success|success|success|success|build=success rust-tests=success binaries=success release=success|a green tag releases" \
        "push|$tag|failure|success|success|success|$none|failing macOS tests publish nothing" \
        "push|$tag|cancelled|success|success|success|$none|no macOS runner publishes nothing" \
        "push|$tag|skipped|success|success|success|$none|macOS never running publishes nothing" \
        "push|$tag|success|failure|success|success|$none|a Linux/Windows failure publishes nothing" \
        "push|$tag|success|success|failure|success|build=failure rust-tests=success binaries=skipped release=skipped|a broken image build publishes nothing" \
        "push|$tag|success|success|success|failure|build=success rust-tests=success binaries=failure release=success|the pushed images still get signed when the binaries failed" \
        "push|$tag|success|success|success|cancelled|build=success rust-tests=success binaries=cancelled release=success|the same when the binaries lose their runner" \
        "workflow_dispatch|$tag|success|success|success|success|build=success rust-tests=success binaries=success release=success|dispatching on a tag releases like a push" \
        "workflow_dispatch|$tag|cancelled|success|success|success|$none|dispatching on a tag is gated like a push"
}

test_branch_scenarios() {
    require_yq || return 0
    local ref ev
    local -a rows=()
    for ref in refs/heads/main refs/heads/v5 refs/heads/auto-patch/20261220-020000; do
        for ev in push workflow_dispatch; do
            rows+=(
                "$ev|$ref|success|success|success|success|build=success rust-tests=success binaries=skipped release=skipped|a green branch builds and never releases"
                "$ev|$ref|cancelled|success|success|success|build=success rust-tests=failure binaries=skipped release=skipped|no macOS runner still builds, and still fails the check"
                "$ev|$ref|failure|success|success|success|build=success rust-tests=failure binaries=skipped release=skipped|failing macOS tests still build, and still fail the check"
                "$ev|$ref|success|failure|success|success|build=skipped rust-tests=failure binaries=skipped release=skipped|a Linux/Windows failure stops the build"
            )
        done
    done
    _check_scenarios "a branch builds without macOS and still reports it" "${rows[@]}"
}

# The simulation is only worth something if the model says no when it should.
test_model_discriminates() {
    local rc
    RESULT=(["a"]=success ["b"]=skipped)
    rc=0
    _eval_if "needs.a.result == 'success'" push refs/heads/x "" || rc=$?
    assert_equals 0 "$rc" "a met condition is true"
    rc=0
    _eval_if "needs.a.result == 'success' && needs.b.result == 'success'" push refs/heads/x "" || rc=$?
    assert_equals 1 "$rc" "one unmet term makes the condition false"
    rc=0
    _eval_if "needs.zzz.result == 'success'" push refs/heads/x "" || rc=$?
    assert_equals 1 "$rc" "a job outside the simulation never counts as passed"
    rc=0
    _eval_if "contains(github.ref, 'v')" push refs/tags/v1 "" 2>/dev/null || rc=$?
    assert_equals 2 "$rc" "an unknown term is an error, not a guess"

    # The implicit success() looks at the whole chain, not only direct needs.
    require_yq || return 0
    local CI_WORKFLOW="$TEST_TEMP_DIR/chain.yml"
    /usr/bin/printf '%s\n' 'jobs:' '  a: {}' '  b: {needs: a}' '  c: {needs: [b]}' >"$CI_WORKFLOW"
    RESULT=(["a"]=success ["b"]=success)
    rc=0
    _ancestors_succeeded c || rc=$?
    assert_equals 0 "$rc" "a chain that all succeeded satisfies success()"
    RESULT=(["a"]=skipped ["b"]=success)
    rc=0
    _ancestors_succeeded c || rc=$?
    assert_equals 1 "$rc" "a skipped job further up the chain does not"
}

# --- wiring the simulation takes for granted ---------------------------------

# A job that lists rust-test-macos waits for its runner whatever its `if:` says,
# so nothing the image builds depend on may reach it.
test_image_jobs_never_reach_macos_job() {
    require_yq || return 0
    local job out
    out="$(_needs "$CI_WORKFLOW" build | /usr/bin/paste -sd, -)" || out="FAILED"
    assert_equals "test,rust-test" "$out" "build needs the unit tests and the gating Rust legs, nothing else"
    for job in integration-test security-test security-scan; do
        out="$(_needs "$CI_WORKFLOW" "$job" | /usr/bin/paste -sd, -)" || out="FAILED"
        assert_equals "build" "$out" "$job needs only build"
    done
    out="$(_needs "$CI_WORKFLOW" rust-test | /usr/bin/paste -sd, -)" || out="FAILED"
    assert_equals "rust-changes" "$out" "rust-test needs only the detector"
}

test_macos_job_shape() {
    require_yq || return 0
    local out want
    out=$(run_yq '.jobs["rust-test-macos"]["runs-on"]' "$CI_WORKFLOW") || out="FAILED"
    assert_contains "$out" "macos-" "rust-test-macos runs on macOS"
    assert_contains "$(bash "$MATRIX_SCRIPT" push main refs/tags/v1)" "\"$out\"" \
        "it is the same macOS image as the gating matrix"
    # gh pr checks keeps one result per name, so a shared name lets this job's
    # skip on a PR hide the matrix's macOS leg while it is still queued.
    local leg
    leg=$(run_yq '.jobs["rust-test"].name' "$CI_WORKFLOW") || leg="FAILED"
    assert_contains "$leg" '${{ matrix.os }}' "the matrix legs are named after their OS"
    want=$(run_yq '.jobs["rust-test-macos"].name' "$CI_WORKFLOW") || want="FAILED"
    assert_not_equals "${leg/'${{ matrix.os }}'/$out}" "$want" "its check name differs from the matrix's macOS leg"
    want='needs.rust-changes.outputs.macos_separate == '"'true'"
    out=$(run_yq '.jobs["rust-test-macos"].if' "$CI_WORKFLOW") || out="FAILED"
    assert_equals "$want" "$out" "rust-test-macos runs exactly when the detector takes macOS out of the matrix"
    out=$(run_yq '.jobs["rust-test-macos"]["continue-on-error"] // "unset"' "$CI_WORKFLOW") || out="FAILED"
    assert_equals "unset" "$out" "a macOS failure is never swallowed"
    want=$(run_yq '.jobs["rust-test"].steps | explode(.)' "$CI_WORKFLOW") || want="FAILED-A"
    out=$(run_yq '.jobs["rust-test-macos"].steps | explode(.)' "$CI_WORKFLOW") || out="FAILED-B"
    assert_contains "$want" "cargo test --workspace" "rust-test runs the workspace tests"
    # An anchor definition may survive explode as a leading `&name` line.
    want="$(/usr/bin/sed '/^&/d' <<<"$want")"
    assert_equals "$want" "$(/usr/bin/sed '/^&/d' <<<"$out")" "macOS runs the same steps in either place"
    # The anchor shares only the steps, so job-level settings can drift.
    local own='del(.name, .needs, .if, .["runs-on"], .strategy, .steps) | sort_keys(.) | @json'
    want=$(run_yq ".jobs[\"rust-test\"] | $own" "$CI_WORKFLOW") || want="FAILED-A"
    out=$(run_yq ".jobs[\"rust-test-macos\"] | $own" "$CI_WORKFLOW") || out="FAILED-B"
    assert_equals "$want" "$out" "both jobs have the same env, defaults, permissions and timeout"
}

test_release_jobs_shape() {
    require_yq || return 0
    local out
    out="$(_needs "$CI_WORKFLOW" release | /usr/bin/paste -sd, -)" || out="FAILED"
    assert_equals "build,rust-test-result,release-binaries" "$out" \
        "release needs the images and the Rust verdict, and waits for the binaries"
    out="$(_needs "$CI_WORKFLOW" release-binaries | /usr/bin/paste -sd, -)" || out="FAILED"
    assert_equals "build,rust-test-result" "$out" "the binaries need the images and the Rust verdict"
    out=$(run_yq '.jobs["release-binaries"].uses' "$CI_WORKFLOW") || out="FAILED"
    assert_equals "./.github/workflows/release-binaries.yml" "$out" "ci.yml calls the binaries workflow"
    out=$(run_yq '.jobs["release-binaries"].with.publish' "$CI_WORKFLOW") || out="FAILED"
    assert_equals "true" "$out" "ci.yml asks it to publish"
    # Checked on their own: in a simulated run a failed Rust verdict stops build
    # first, which would hide the loss of a direct dependency on it.
    local cond row build verdict binaries want rc violations=0
    cond=$(run_yq '.jobs["release-binaries"].if' "$CI_WORKFLOW") || cond="FAILED"
    for row in "success|success|0" "success|failure|1" "success|cancelled|1" \
        "success|skipped|1" "failure|success|1" "skipped|success|1"; do
        IFS='|' read -r build verdict want <<<"$row"
        RESULT=(["build"]="$build" ["rust-test-result"]="$verdict")
        rc=0
        _eval_if "$cond" push refs/tags/v1.2.3 "" || rc=$?
        if [ "$rc" != "$want" ]; then
            /usr/bin/echo "  binaries: build=$build rust-tests=$verdict: expected $want, got $rc"
            violations=$((violations + 1))
        fi
    done
    assert_equals 0 "$violations" "the binaries require the images and the Rust verdict themselves"
    violations=0
    cond=$(run_yq '.jobs.release.if' "$CI_WORKFLOW") || cond="FAILED"
    for row in "success|success|success|0" "success|failure|success|1" \
        "success|cancelled|success|1" "success|skipped|success|1" \
        "failure|success|success|1" "skipped|success|success|1" \
        "success|success|failure|0" "success|success|cancelled|0"; do
        IFS='|' read -r build verdict binaries want <<<"$row"
        RESULT=(["build"]="$build" ["rust-test-result"]="$verdict" ["release-binaries"]="$binaries")
        rc=0
        _eval_if "$cond" push refs/tags/v1.2.3 "" || rc=$?
        if [ "$rc" != "$want" ]; then
            /usr/bin/echo "  build=$build rust-tests=$verdict binaries=$binaries: expected $want, got $rc"
            violations=$((violations + 1))
        fi
    done
    assert_equals 0 "$violations" "release requires the images and the Rust verdict itself, and signs without the binaries"
    # The job runs without the binaries, so its publish step has to check them.
    out=$(run_yq '.jobs.release.steps[] | select(.uses == "softprops/action-gh-release*") | .if' "$CI_WORKFLOW") || out="FAILED"
    assert_equals "steps.release_state.outputs.skip != 'true' && needs.release-binaries.result == 'success'" "$out" \
        "a release is never published without its binaries"
    # A called workflow can't raise its token above the caller's.
    out=$(run_yq '.jobs["release-binaries"].permissions.contents' "$CI_WORKFLOW") || out="FAILED"
    assert_equals "write" "$out" "the caller grants the permission the upload needs"
}

test_binaries_workflow_publishes_only_when_called() {
    require_yq || return 0
    local out cond rc
    out=$(run_yq '(.on // .["on"]) | keys | sort_by(.) | join(",")' "$BINARIES_WORKFLOW") || out="FAILED"
    assert_equals "workflow_call,workflow_dispatch" "$out" "it has no tag trigger of its own"
    out=$(run_yq '(.on // .["on"]).workflow_call.inputs.publish | .type + "," + (.default | tostring)' "$BINARIES_WORKFLOW") || out="FAILED"
    assert_equals "boolean,false" "$out" "publishing is opt-in"
    out=$(run_yq '(.on // .["on"]).workflow_dispatch.inputs.publish // "none"' "$BINARIES_WORKFLOW") || out="FAILED"
    assert_equals "none" "$out" "a manual run can't ask to publish"

    out=$(run_yq '[.jobs.release.needs] | flatten | join(",")' "$BINARIES_WORKFLOW") || out="FAILED"
    assert_equals "build" "$out" "the upload waits for the binary builds"
    cond=$(run_yq '.jobs.release.if' "$BINARIES_WORKFLOW") || cond="FAILED"
    # Without a status function GitHub adds success(), which is false here: on a
    # tag the caller has a skipped ancestor (rust-test-macos).
    assert_contains "$cond" '!cancelled()' "the upload isn't skipped by ci.yml's skipped jobs"
    out=$(run_yq '.jobs.build.if' "$BINARIES_WORKFLOW") || out="FAILED"
    assert_equals '${{ !cancelled() }}' "$out" "nor are the binary builds"
    # A called run shares ci.yml's artifacts, so an unfiltered download would
    # also fetch test results and Docker build records.
    out=$(run_yq '.jobs.release.steps[] | select(.uses == "actions/download-artifact*") | .with.pattern' "$BINARIES_WORKFLOW") || out="FAILED"
    assert_equals "stibbons-*" "$out" "it downloads only the binaries"
    out=$(run_yq '.jobs.build.steps[] | select(.uses == "actions/upload-artifact*") | .with.name' "$BINARIES_WORKFLOW") || out="FAILED"
    assert_equals 'stibbons-${{ matrix.target }}' "$out" "the build uploads under a name that download matches"
    out=$(run_yq '.jobs.release.steps[] | select(.uses == "softprops/action-gh-release*") | .with.fail_on_unmatched_files' "$BINARIES_WORKFLOW") || out="FAILED"
    assert_equals "true" "$out" "missing binaries fail the upload instead of publishing without them"
    # build result | ref | publish | expected | why
    local row build ref publish want why violations=0
    for row in \
        "success|refs/tags/v1.2.3|true|0|a called tag run publishes" \
        "success|refs/tags/v1.2.3||1|a manual run on a tag does not publish" \
        "success|refs/tags/v1.2.3|false|1|a caller that doesn't ask does not publish" \
        "success|refs/heads/main|true|1|a branch never publishes" \
        "failure|refs/tags/v1.2.3|true|1|a failed binary build does not publish" \
        "cancelled|refs/tags/v1.2.3|true|1|a cancelled binary build does not publish"; do
        IFS='|' read -r build ref publish want why <<<"$row"
        RESULT=(["build"]="$build")
        rc=0
        _eval_if "$cond" push "$ref" "$publish" || rc=$?
        if [ "$rc" != "$want" ]; then
            /usr/bin/echo "  build=$build $ref publish=${publish:-<unset>}: expected $want, got $rc — $why"
            violations=$((violations + 1))
        fi
    done
    assert_equals 0 "$violations" "the upload job runs only for a called tag run with good binaries"
}

# _release_creators DIR: every job that creates a release in one of the usual
# ways, as file:job.
_release_creators() {
    local file jobs job
    local pattern='action-gh-release|create-release|release-action|goreleaser|gh release create|createRelease|gh api .*(POST|--method|-f ).*releases|releases.*(POST|--method|-f )'
    for file in "$1"/*.yml "$1"/*.yaml; do
        [ -f "$file" ] || continue
        jobs="$(run_yq ".jobs | to_entries | .[] | select([.value.steps[] | (.uses // \"\") + \" \" + (.run // \"\")] | join(\" \") | test(\"$pattern\")) | .key" "$file")" || return 1
        while IFS= read -r job; do
            [ -z "$job" ] || /usr/bin/echo "${file##*/}:$job"
        done <<<"$jobs"
    done
}

# Any other job that creates a release would bypass every gate above, whether
# it is in a new workflow or in one of these two.
test_no_other_release_creator() {
    require_yq || return 0
    local out
    out="$(_release_creators "$WORKFLOW_DIR" | /usr/bin/sort | /usr/bin/paste -sd, -)" || out="FAILED"
    assert_equals "ci.yml:release,release-binaries.yml:release" "$out" "only the two gated jobs can create a release"

    # The scan has to recognise each form, and leave a read-only lookup alone.
    local dir="$TEST_TEMP_DIR/creators" n=0 step
    /usr/bin/mkdir -p "$dir"
    for step in 'uses: softprops/action-gh-release@v2' 'uses: actions/create-release@v1' \
        'uses: ncipollo/release-action@v1' 'uses: goreleaser/goreleaser-action@v6' \
        'run: gh release create v1' 'run: gh api -X POST repos/o/r/releases' \
        'run: gh api repos/o/r/releases -f tag_name=v1' 'run: github.rest.repos.createRelease()'; do
        n=$((n + 1))
        /usr/bin/printf 'jobs:\n  bad:\n    steps:\n      - %s\n' "$step" >"$dir/$n.yaml"
    done
    /usr/bin/printf 'jobs:\n  ok:\n    steps:\n      - run: gh api repos/o/r/releases/tags/v1 --jq .immutable\n' >"$dir/ok.yml"
    out="$(_release_creators "$dir" | /usr/bin/sort | /usr/bin/paste -sd, -)" || out="FAILED"
    assert_equals "1.yaml:bad,2.yaml:bad,3.yaml:bad,4.yaml:bad,5.yaml:bad,6.yaml:bad,7.yaml:bad,8.yaml:bad" "$out" \
        "the scan recognises each way to create a release"
}

run_test test_tag_scenarios "v* tag: nothing is published unless macOS passed"
run_test test_branch_scenarios "branch: images build without macOS, the check still fails"
run_test test_model_discriminates "the scheduling model rejects unmet and unknown conditions"
run_test test_image_jobs_never_reach_macos_job "image jobs never wait for the macOS job"
run_test test_macos_job_shape "rust-test-macos runs the same tests on the same image"
run_test test_release_jobs_shape "both release jobs hang off the Rust verdict"
run_test test_binaries_workflow_publishes_only_when_called "release-binaries.yml publishes only for ci.yml"
run_test test_no_other_release_creator "no other workflow creates a release"

generate_report
