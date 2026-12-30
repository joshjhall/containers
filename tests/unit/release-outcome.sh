#!/usr/bin/env bash
# Unit tests for bin/release-outcome.sh and the workflow that runs it.
#
# v4.24.1 was announced as deployed when only its tag existed: GitHub had no
# macOS runner, and the release was never published. So "released" may only be
# said when a published release was found, and every other ending has to say so.
#
# gh, curl and sleep are replaced through the script's own overrides; the fake
# gh runs the shipped jq filters on GitHub-shaped JSON.
#
# Run via: ./tests/run_unit_tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/framework.sh
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "Release outcome: report what was published, retry missing runners"

# shellcheck source=tests/framework/helpers/required-checks.sh
source "$SCRIPT_DIR/../framework/helpers/required-checks.sh"

# Overridable so a mutation check can point the suite at scratch copies.
OUTCOME="${OUTCOME:-$PROJECT_ROOT/bin/release-outcome.sh}"
WORKFLOW_DIR="${WORKFLOW_DIR:-$PROJECT_ROOT/.github/workflows}"

OK='{"name":"Run Tests","conclusion":"success","runner_id":7,"steps":[{}]}'
SKIP='{"name":"Create Release","conclusion":"skipped","runner_id":null,"steps":[]}'
STARVED='{"name":"Build x86_64-apple-darwin","conclusion":"cancelled","runner_id":0,"steps":[]}'
TIMEOUT='{"name":"Slow job","conclusion":"cancelled","runner_id":7,"steps":[{}]}'
FAILED='{"name":"Sign Images","conclusion":"failure","runner_id":7,"steps":[{}]}'
LINTS='{"name":"Rust lints on latest stable (non-blocking)","conclusion":"failure","runner_id":7,"steps":[{}]}'
ROLLUP='{"name":"Rust Tests","conclusion":"failure","runner_id":7,"steps":[{}]}'
PUBLISHED='[{"tag_name":"v1.2.3","draft":false,"html_url":"https://x/v1.2.3"}]'
DRAFT='[{"tag_name":"v1.2.3","draft":true,"html_url":"https://x/draft"}]'
OTHER='[{"tag_name":"v1.2.2","draft":false,"html_url":"https://x/v1.2.2"}]'

# _outcome ATTEMPT CONCLUSION RELEASES JOB...: run the script. Leaves its exit
# code in RC, and what it did in $WORK/{sent,calls,slept}.
# FAKE_FAIL=<part of a call> makes that gh call fail, only FAKE_FAIL_TIMES times
# if set; FAKE_NOW is the state after
# the wait.
_outcome() {
    local attempt="$1" conclusion="$2" releases="$3"
    shift 3
    WORK="$TEST_TEMP_DIR/work"
    command rm -rf "$WORK"
    command mkdir -p "$WORK"
    : >"$WORK/sent"
    : >"$WORK/calls"
    printf '{"run_attempt":%s,"status":"completed","conclusion":"%s"}' "$attempt" "$conclusion" >"$WORK/run.json"
    printf '%s' "$releases" >"$WORK/releases.json"
    printf '{"jobs":[%s]}' "$(IFS=, && printf '%s' "$*")" >"$WORK/jobs.json"

    command cat >"$WORK/gh" <<'GH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$WORK/calls"
if [ -n "${FAKE_FAIL:-}" ] && [[ "$*" == *"$FAKE_FAIL"* ]]; then
    printf x >>"$WORK/failures"
    if [ "$(command wc -c <"$WORK/failures")" -le "${FAKE_FAIL_TIMES:-99}" ]; then
        echo "HTTP 502 from the fake" >&2
        [ -z "${FAKE_RERUN_WORKED:-}" ] || printf '{"run_attempt":3,"status":"queued"}' >"$WORK/run.json"
        exit 1
    fi
fi
[ "$1" = api ] || exit 0
shift
while [ $# -gt 0 ]; do
    case "$1" in
        --jq) filter="$2"; shift ;;
        --paginate) ;;
        *) path="${1%%\?*}" ;;
    esac
    shift
done
case "$path" in
    repos/o/r/actions/runs/42) db=run ;;
    repos/o/r/actions/runs/42/jobs) db=jobs ;;
    repos/o/r/releases) db=releases ;;
    *) exit 9 ;;
esac
command jq -r "$filter" "$WORK/$db.json"
GH
    command cat >"$WORK/curl" <<'CURL'
#!/usr/bin/env bash
for arg in "$@"; do
    case "$arg" in title=* | message=* | priority=*) printf '%s\n' "$arg" >>"$WORK/sent" ;; esac
done
[ -z "${FAKE_CURL_FAIL:-}" ] || exit 22
CURL
    command cat >"$WORK/sleep" <<'SLEEP'
#!/usr/bin/env bash
printf '%s' "$1" >"$WORK/slept"
[ -z "${FAKE_NOW:-}" ] || printf '%s' "$FAKE_NOW" >"$WORK/run.json"
SLEEP
    command chmod +x "$WORK/gh" "$WORK/curl" "$WORK/sleep"
    RC=0
    export WORK
    GH="$WORK/gh" CURL="$WORK/curl" SLEEP="$WORK/sleep" GH_REPO=o/r \
        PUSHOVER_TOKEN=t PUSHOVER_USER=u FAKE_FAIL="${FAKE_FAIL:-}" FAKE_NOW="${FAKE_NOW:-}" \
        FAKE_CURL_FAIL="${FAKE_CURL_FAIL:-}" FAKE_FAIL_TIMES="${FAKE_FAIL_TIMES:-}" \
        FAKE_RERUN_WORKED="${FAKE_RERUN_WORKED:-}" CAN_RETRY="${CAN_RETRY:-true}" \
        bash "$OUTCOME" v1.2.3 42 >"$WORK/out" 2>&1 || RC=$?
}

# _expect RC TITLE PRIORITY RERUNS LABEL. No title means no message at all.
_expect() {
    local titles priorities reruns
    titles="$(command sed -n 's/^title=//p' "$WORK/sent")"
    priorities="$(command sed -n 's/^priority=//p' "$WORK/sent")"
    reruns="$(command grep -c '^run rerun 42 --failed' "$WORK/calls" || true)"
    assert_equals "$1|$2|$3|$4" "$RC|$titles|$priorities|$reruns" "$5"
}

test_published() {
    _outcome 1 success "$PUBLISHED" "$OK"
    _expect 0 "✅ v1.2.3 released" 0 0 "a published release is announced"
    assert_file_contains "$WORK/sent" "https://x/v1.2.3" "with its link"
    _outcome 2 failure "$PUBLISHED" "$OK" "$STARVED"
    _expect 0 "⚠️ v1.2.3 released, but CI failed" 1 0 "a published release with a failed job is not retried"
}

test_never_claims_a_release_without_one() {
    local releases
    for releases in '[]' "$DRAFT" "$OTHER"; do
        _outcome 1 success "$releases" "$OK" "$SKIP"
        _expect 0 "❌ v1.2.3 was NOT released" 1 0 "a green run without a published release is an alert ($releases)"
    done
}

test_missing_runner_is_retried() {
    _outcome 1 failure '[]' "$OK" "$STARVED" "$SKIP"
    _expect 0 "⏳ v1.2.3 delayed, not released yet" -1 1 "v4.24.1: no macOS runner is retried, with one quiet message"
    assert_equals 1800 "$(command cat "$WORK/slept")" "after half an hour"
    _outcome 2 failure '[]' "$OK" "$STARVED" "$SKIP"
    _expect 0 "" "" 1 "later retries are quiet"
    _outcome 1 failure '[]' "$STARVED" "$ROLLUP"
    _expect 0 "⏳ v1.2.3 delayed, not released yet" -1 1 "the Rust Tests rollup failing with it doesn't prevent that"
    _outcome 2 failure '[]' "$STARVED" "$LINTS"
    _expect 0 "" "" 1 "nor do the non-blocking lints"
    _outcome 10 failure '[]' "$STARVED"
    _expect 0 "❌ v1.2.3 was NOT released" 1 0 "after 10 attempts it gives up and says so"
    assert_file_contains "$WORK/sent" "gh run rerun 42 --failed" "with the command to retry"
}

test_real_failures_are_not_retried() {
    _outcome 1 failure '[]' "$OK" "$FAILED"
    _expect 0 "❌ v1.2.3 was NOT released" 1 0 "a failed job alerts"
    assert_file_contains "$WORK/sent" "Sign Images" "and is named"
    _outcome 1 failure '[]' "$STARVED" "$FAILED"
    _expect 0 "❌ v1.2.3 was NOT released" 1 0 "even when a runner was missing as well"
    _outcome 1 failure '[]' "$TIMEOUT"
    _expect 0 "❌ v1.2.3 was NOT released" 1 0 "a job that ran and was cut off is a failure"
    _outcome 1 failure '[]' "$ROLLUP"
    _expect 0 "❌ v1.2.3 was NOT released" 1 0 "the rollup alone is not a missing runner"
    _outcome 1 cancelled '[]' "$STARVED"
    _expect 0 "❌ v1.2.3 was NOT released" 1 0 "a run someone cancelled is not restarted"
}

test_manual_rerun_wins() {
    FAKE_NOW='{"run_attempt":3,"status":"in_progress"}' _outcome 2 failure '[]' "$STARVED"
    _expect 0 "" "" 0 "a run restarted by hand during the wait is left alone"
}

test_own_failures_are_loud() {
    local call
    for call in "api repos/o/r/actions/runs/42 " "runs/42/jobs" "o/r/releases"; do
        FAKE_FAIL="$call" _outcome 1 success "$PUBLISHED" "$OK"
        _expect 1 "⚠️ v1.2.3: release status unknown" 1 0 "an API error is reported as unknown ($call)"
    done
    FAKE_FAIL="run rerun" _outcome 2 failure '[]' "$STARVED"
    _expect 0 "❌ v1.2.3 was NOT released" 1 5 "a retry that keeps failing alerts"
    assert_file_contains "$WORK/sent" "HTTP 502 from the fake" "with GitHub's own error"
    FAKE_CURL_FAIL=1 _outcome 1 success "$PUBLISHED" "$OK"
    assert_equals 1 "$RC" "an undeliverable message fails the job"
}

test_short_outages_are_survived() {
    FAKE_FAIL="run rerun" FAKE_FAIL_TIMES=2 _outcome 2 failure '[]' "$STARVED"
    _expect 0 "" "" 3 "a re-run request is repeated until it works"
    FAKE_FAIL="run rerun" FAKE_RERUN_WORKED=1 _outcome 2 failure '[]' "$STARVED"
    _expect 0 "" "" 1 "but not when it worked despite the error"
    local call
    for call in "api repos/o/r/actions/runs/42 " "runs/42/jobs" "o/r/releases"; do
        FAKE_FAIL="$call" FAKE_FAIL_TIMES=2 _outcome 1 success "$PUBLISHED" "$OK"
        _expect 0 "✅ v1.2.3 released" 0 0 "a read is repeated too ($call)"
    done
}

test_without_a_token_that_can_retry() {
    CAN_RETRY=false _outcome 1 failure '[]' "$STARVED" "$SKIP"
    _expect 0 "❌ v1.2.3 was NOT released" 1 0 "no retry is promised or tried"
    assert_equals "1" "$(command grep -c '^title=' "$WORK/sent")" "one message, not a 'delayed' one first"
    assert_false [ -e "$WORK/slept" ] "and it doesn't wait first"
    assert_file_contains "$WORK/sent" "gh run rerun 42 --failed" "it gives the command to run by hand"
    assert_file_contains "$WORK/sent" "CI_APP_PRIVATE_KEY" "and says what may be broken"
    CAN_RETRY=false _outcome 1 success "$PUBLISHED" "$OK"
    _expect 0 "✅ v1.2.3 released" 0 0 "a published release is still announced"
    assert_file_contains "$WORK/sent" "CI_APP_PRIVATE_KEY" "with the failed token mentioned"
    _outcome 1 success "$PUBLISHED" "$OK"
    assert_file_not_contains "$WORK/sent" "CI_APP_PRIVATE_KEY" "which is otherwise left out"
}

test_workflow_wiring() {
    require_yq || return 0
    assert_equals "Rust lints on latest stable (non-blocking)|Rust Tests" \
        "$(run_yq '.jobs["rust-latest-stable"].name + "|" + .jobs["rust-test-result"].name' "$WORKFLOW_DIR/ci.yml")" \
        "the jobs it ignores still have those names"
    local wf="$WORKFLOW_DIR/release-outcome.yml" out
    out=$(run_yq '(.on // .["on"]).workflow_run | (.workflows | join(",")) + "|" + (.types | join(","))' "$wf") || out="FAILED"
    assert_equals "$(run_yq '.name' "$WORKFLOW_DIR/ci.yml")|completed" "$out" "it follows ci.yml by its current name"
    out=$(run_yq '.jobs.report.if' "$wf") || out="FAILED"
    assert_contains "$out" "workflow_run.event == 'push'" "a pull request can't trigger it"
    assert_not_contains "$out" "conclusion" "it looks at every ending, not only failures"
    out=$(run_yq '.jobs.report["timeout-minutes"]' "$wf") || out=0
    assert_true [ "$out" -gt 30 ] "the job outlives the wait before a retry"
    out=$(run_yq '.jobs.report.steps | .[-1] | .run + "|" + .env.GH_TOKEN' "$wf") || out="FAILED"
    assert_equals './bin/release-outcome.sh "$TAG" "$RUN_ID"|${{ steps.app.outputs.token || github.token }}' "$out" \
        "the retry uses a token whose runs trigger workflows, and reads work without it"
    out=$(run_yq '.jobs.report.steps[] | select(.id == "app") | .["continue-on-error"]' "$wf") || out="FAILED"
    assert_equals "true" "$out" "without a token the script still runs, and reports it"
    out=$(run_yq '.jobs.report.steps[] | select(.id == "app") | (.uses | sub("@.*", "")) + "|" + .with["permission-actions"]' "$wf") || out="FAILED"
    assert_equals "actions/create-github-app-token|write" "$out" "the App's token may re-run a workflow"
    out=$(run_yq '.jobs.report.steps | .[-1] | .env.CAN_RETRY' "$wf") || out="FAILED"
    assert_equals "\${{ steps.app.outcome == 'success' }}" "$out" "the script is told when there is no such token"
    out=$(run_yq '.permissions | .actions + "|" + .contents' "$wf") || out="FAILED"
    assert_equals "read|read" "$out" "GITHUB_TOKEN can read the outcome, and only read"
    # The message that started this: sent when only the tag had been pushed.
    out=$(run_yq '[.jobs["post-merge"].steps[] | select(.run == "*title=*") | .run] | join(" ")' "$WORKFLOW_DIR/auto-patch.yml") || out="FAILED"
    assert_contains "$out" "tagged, not released yet" "auto-patch.yml only announces the tag"
    assert_not_contains "$out" "✅" "and never a success"
}

run_test test_published "a published release is announced"
run_test test_never_claims_a_release_without_one "no release is claimed without one"
run_test test_without_a_token_that_can_retry "without the App's token it reports, and never promises a retry"
run_test test_missing_runner_is_retried "a missing runner is retried, within limits"
run_test test_real_failures_are_not_retried "real failures alert instead"
run_test test_manual_rerun_wins "a manual re-run is left alone"
run_test test_own_failures_are_loud "the script's own failures are reported"
run_test test_short_outages_are_survived "short GitHub outages don't end the retries"
run_test test_workflow_wiring "the workflows are wired to it"

generate_report
