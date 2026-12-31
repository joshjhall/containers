#!/usr/bin/env bash
# auto-patch.yml acts through a GitHub App token that each job mints for itself
# (#2109). A permission dropped from one of them would only show in a real weekly
# run, some of it in a step that may fail quietly, so pin them here.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/framework.sh
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

# shellcheck source=tests/framework/helpers/required-checks.sh
source "$SCRIPT_DIR/../framework/helpers/required-checks.sh"

test_suite "auto-patch App token"

AUTO_PATCH="${AUTO_PATCH:-$PROJECT_ROOT/.github/workflows/auto-patch.yml}"
TOKEN='${{ steps.app.outputs.token }}'

# _job JOB PERMISSIONS: the job mints exactly these, first, and checks out with it.
_job() {
    local out
    out="$(run_yq ".jobs[\"$1\"].steps[0] | .id + \"|\" + (.uses | sub(\"@.*\", \"\"))" "$AUTO_PATCH")" || out="FAILED"
    assert_equals "app|actions/create-github-app-token" "$out" "$1 mints its token first"
    out="$(run_yq "[.jobs[\"$1\"].steps[0].with | to_entries[] | select(.key == \"permission-*\") | (.key | sub(\"permission-\", \"\")) + \":\" + .value] | sort_by(.) | join(\" \")" "$AUTO_PATCH")" || out="FAILED"
    assert_equals "$2" "$out" "$1 asks for exactly what it uses"
    out="$(run_yq ".jobs[\"$1\"].steps[] | select(.uses == \"actions/checkout*\") | .with.token" "$AUTO_PATCH")" || out="FAILED"
    assert_equals "$TOKEN" "$out" "$1 checks out, and so pushes, with it"
    out="$(run_yq "[.jobs[\"$1\"].steps[].env.GH_TOKEN | select(. != null)] | unique | join(\" \")" "$AUTO_PATCH")" || out="FAILED"
    assert_equals "$3" "$out" "$1 gives gh no other token"
}

test_each_job_mints_what_it_uses() {
    require_yq || return 0
    _job version-check "contents:write workflows:write" ""
    _job auto-merge "contents:write issues:write pull-requests:write workflows:write" "$TOKEN"
    _job post-merge "actions:write contents:write pull-requests:write workflows:write" "$TOKEN"
}

test_publish_step_gets_the_token() {
    require_yq || return 0
    local out
    out="$(run_yq '[.jobs["version-check"].steps[] | select(.env.APP_TOKEN != null) | .env.APP_TOKEN + "|" + .run] | join("")' "$AUTO_PATCH")" || out="FAILED"
    assert_contains "$out" "$TOKEN|" "the publish step is given the App's token"
    assert_contains "$out" 'GH_TOKEN="$APP_TOKEN" gh_api_publish_branch' "and publishes the branch with it"
}

test_no_stored_token_is_left() {
    local out
    out="$(command grep -rln 'secrets\.AUTO_PATCH_TOKEN' "$PROJECT_ROOT/.github" || true)"
    assert_equals "" "$out" "no workflow uses the old personal access token"
}

run_test test_each_job_mints_what_it_uses "each job mints exactly the permissions it uses"
run_test test_publish_step_gets_the_token "the patch branch is published with the App's token"
run_test test_no_stored_token_is_left "AUTO_PATCH_TOKEN is used nowhere"

generate_report
