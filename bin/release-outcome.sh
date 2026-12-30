#!/usr/bin/env bash
# release-outcome.sh — report how a release tag's CI run really ended, and retry
# it when GitHub had no runner for it.
#
# "Released" is only ever said after finding the published GitHub Release: a tag,
# or a green job, doesn't prove there is one.
#
#   published, run passed   announce it
#   published, run failed   alert: the release is out, but a job failed
#   no runner               re-run the failed jobs after a wait, up to MAX_ATTEMPTS
#   anything else           alert: not released
#
# Usage: release-outcome.sh TAG RUN_ID
#
# Environment:
#   GH_REPO, GH_TOKEN               GH_TOKEN must be allowed to re-run workflows
#   CAN_RETRY                       false when GH_TOKEN can only read: report, but
#                                   never promise or try a re-run (default true)
#   PUSHOVER_TOKEN, PUSHOVER_USER
#   MAX_ATTEMPTS                    run attempts before giving up (default 10)
#   RETRY_WAIT                      seconds before a re-run (default 1800)
#   GH_TRIES, GH_DELAY              tries per GitHub call (default 5) and seconds
#                                   between them (default 60)
#   GH, CURL, SLEEP                 command overrides for tests
#
# Exit: 0 when the outcome was reported or a retry started, 1 when this script
#       itself could not do its job, 2 on wrong usage.

set -euo pipefail

GH="${GH:-gh}"
CURL="${CURL:-curl}"
SLEEP="${SLEEP:-sleep}"
# macOS shortages have lasted over 8 hours (2026-12-23). Each attempt queues for
# 15 minutes before GitHub gives up, so the defaults cover about 7.
MAX_ATTEMPTS="${MAX_ATTEMPTS:-10}"
RETRY_WAIT="${RETRY_WAIT:-1800}"
GH_TRIES="${GH_TRIES:-5}"
GH_DELAY="${GH_DELAY:-60}"
CAN_RETRY="${CAN_RETRY:-true}"
# Goes under every message, a success too: a broken key should not wait for the
# next runner shortage to be noticed.
note=""
[ "$CAN_RETRY" = true ] || note="

The CI App's token could not be minted, so automatic retries are off. The
Release Outcome run's log says why: a bad CI_APP_PRIVATE_KEY, a permission the
App lacks, or a GitHub outage."

if [ $# -ne 2 ]; then
    printf 'Usage: %s TAG RUN_ID\n' "${0##*/}" >&2
    exit 2
fi
TAG="$1"
RUN_ID="$2"
: "${GH_REPO:?}" "${PUSHOVER_TOKEN:?}" "${PUSHOVER_USER:?}"
RUN_URL="https://github.com/$GH_REPO/actions/runs/$RUN_ID"

# _notify PRIORITY TITLE MESSAGE: -1 is silent, 0 normal, 1 bypasses quiet hours.
_notify() {
    printf '%s\n%s\n' "$2" "$3$note"
    # --form-string: a value starting with @ or < must not be read as a file.
    "$CURL" -fsS --retry 3 -o /dev/null \
        --form-string "token=$PUSHOVER_TOKEN" \
        --form-string "user=$PUSHOVER_USER" \
        --form-string "title=$2" \
        --form-string "message=$3$note" \
        --form-string "priority=$1" \
        https://api.pushover.net/1/messages.json || return 1
}

# _gh ARG...: a read-only gh call that survives short GitHub outages. They tend
# to come with runner shortages, and one failed call would end the retries.
_gh() {
    local try=1 out
    until out="$("$GH" "$@")"; do
        [ "$try" -lt "$GH_TRIES" ] || return 1
        "$SLEEP" "$GH_DELAY"
        try=$((try + 1))
    done
    printf '%s\n' "$out"
}

_give_up() {
    _notify 1 "❌ $TAG was NOT released" "$1

Once fixed, retry with:
gh run rerun $RUN_ID --failed

$RUN_URL"
}

# Whatever goes wrong below, don't leave the last message saying "building".
_on_error() {
    trap - ERR
    _notify 1 "⚠️ $TAG: release status unknown" "Checking or retrying the release failed. Look at the run:
$RUN_URL" || true
    exit 1
}
trap _on_error ERR

run="$(_gh api "repos/$GH_REPO/actions/runs/$RUN_ID" --jq '"\(.run_attempt) \(.conclusion)"')"
read -r attempt conclusion <<<"$run"
[[ "$attempt" =~ ^[0-9]+$ ]]

# Latest attempt of each job. A job GitHub found no runner for is cancelled with
# runner 0 and no steps. One line per bad job: "starved|failed<TAB>name".
jobs="$(_gh api --paginate "repos/$GH_REPO/actions/runs/$RUN_ID/jobs?per_page=100" --jq '
    .jobs[] | select(.conclusion != "success" and .conclusion != "skipped")
    | (if .conclusion == "cancelled" and .runner_id == 0 and (.steps | length) == 0
       then "starved" else "failed" end) + "\t" + .name')"
starved="$(command sed -n 's/^starved\t//p' <<<"$jobs")"
# Two failures don't count: "Rust Tests" only sums up the test jobs, so it fails
# along with them, and the latest-stable lints never block a release.
failed="$(command sed -n '/^failed\tRust Tests$/d
    /^failed\tRust lints on latest stable (non-blocking)$/d
    s/^failed\t//p' <<<"$jobs")"
all_bad="$(command sed -n 's/^[a-z]*\t//p' <<<"$jobs")"

# The list also tells "not published" (empty) apart from an API error.
published="$(TAG="$TAG" _gh api --paginate "repos/$GH_REPO/releases?per_page=100" \
    --jq '.[] | select(.tag_name == env.TAG and .draft == false) | .html_url')"

if [ -n "$published" ]; then
    if [ "$conclusion" = "success" ]; then
        _notify 0 "✅ $TAG released" "Published with all its files:
$published"
    else
        _notify 1 "⚠️ $TAG released, but CI failed" "The release is public, but these jobs did not pass:
${all_bad:-(run ended as $conclusion)}

$published
$RUN_URL"
    fi
    exit 0
fi

# A run someone cancelled has the same kind of jobs, but isn't a "failure".
if [ "$conclusion" != "failure" ] || [ -z "$starved" ] || [ -n "$failed" ]; then
    _give_up "Nothing was published. Jobs that did not pass:
${all_bad:-(none; the run ended as $conclusion)}"
    exit 0
fi

if [ "$CAN_RETRY" != true ]; then
    _give_up "GitHub had no runner for:
$starved"
    exit 0
fi

if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
    _give_up "GitHub had no runner in $attempt attempts for:
$starved"
    exit 0
fi

# Once is enough; the final outcome gets its own message.
if [ "$attempt" -eq 1 ]; then
    _notify -1 "⏳ $TAG delayed, not released yet" "GitHub had no runner for:
$starved

Retrying automatically, up to $MAX_ATTEMPTS attempts.
$RUN_URL"
fi

printf 'Attempt %s of %s had no runner; re-running in %ss.\n' "$attempt" "$MAX_ATTEMPTS" "$RETRY_WAIT"
"$SLEEP" "$RETRY_WAIT"
try=1
while :; do
    # Someone may have re-run it by hand during the wait, or a request that
    # looked failed may have worked.
    now="$(_gh api "repos/$GH_REPO/actions/runs/$RUN_ID" --jq '"\(.run_attempt) \(.status)"')"
    if [ "$now" != "$attempt completed" ]; then
        printf 'The run was already restarted (%s); leaving it alone.\n' "$now"
        exit 0
    fi
    if error="$("$GH" run rerun "$RUN_ID" --failed -R "$GH_REPO" 2>&1)"; then
        exit 0
    fi
    printf 'Re-run request %s failed: %s\n' "$try" "$error" >&2
    [ "$try" -lt "$GH_TRIES" ] || break
    "$SLEEP" "$GH_DELAY"
    try=$((try + 1))
done
_give_up "GitHub had no runner for:
$starved

The automatic retry failed too (403: the CI App may lack Actions: write; 401: its
one-hour token ran out):
$error"
