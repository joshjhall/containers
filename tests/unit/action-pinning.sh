#!/usr/bin/env bash
# Unit tests for GitHub Actions supply-chain pinning policy (issue #650).
#
# Background: GitHub Actions referenced by mutable tags (`@v3`, `@v0.36.0`,
# `@stable`) can be silently re-pointed by a force-pushed tag — accidentally,
# or via an upstream account/repo compromise — so a workflow starts running
# different code with NO diff in this repository. `evidence-run.yml` is the
# sharpest case because its runs carry `secrets.CONTAINERS_DB_PAT`.
#
# Policy (see docs/security/action-pinning.md): every `uses:` in
# .github/workflows/ and .github/actions/ names a full 40-hex commit SHA with a
# trailing `# vX.Y.Z` comment, whoever owns the action. GitHub's own actions
# were exempt until #2081. Local (`./…`) refs are this repo's own code.
#
# The guard is fail-closed: a `uses:` line in any form it does not recognise
# (quoted, inline map, docker://) is a violation, not something to skip over.
#
# Run via: ./tests/run_unit_tests.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=tests/framework.sh
source "$SCRIPT_DIR/../framework.sh"

init_test_framework

test_suite "GitHub Actions pinning policy"

SCANNED_DIRS=("$PROJECT_ROOT/.github/workflows" "$PROJECT_ROOT/.github/actions")

# A YAML `uses` key, bare or quoted, at the start of a line, after a list dash,
# or inside an inline map. After a quoted key the colon needs no space
# (`{"uses":"x"}`), and `? uses` is YAML's explicit-key form. Comment lines are
# dropped before this is applied.
USES_KEY_RE="(^|[[:space:],{])uses[[:space:]]*:([[:space:]]|\$)|[\"']uses[\"'][[:space:]]*:|\\?[[:space:]]+[\"']?uses"

USES_PREFIX='^[^:]+:[0-9]+:[[:space:]]*(-[[:space:]]+)?uses: '
# Only paths this guard scans: an action.yml elsewhere would go unchecked. No
# segment may start with a dot, so `..` cannot leave the scanned tree.
LOCAL_RE="${USES_PREFIX}\\./\\.github/(actions|workflows)(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)+\$"
PINNED_RE="${USES_PREFIX}[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)+@[0-9a-f]{40} # v[0-9]+\\.[0-9]+\\.[0-9]+\$"
# dtolnay/rust-toolchain publishes no vX.Y.Z release: it is pinned to a commit
# of its `stable` branch. The one exception to the comment rule.
RUST_TOOLCHAIN_RE="${USES_PREFIX}dtolnay/rust-toolchain@[0-9a-f]{40} # stable branch\$"

# Every `uses:` line under the given directories, as file:line:text.
all_uses() {
    /usr/bin/grep -rnE --include='*.yml' --include='*.yaml' "$USES_KEY_RE" "$@" |
        /usr/bin/grep -vE '^[^:]+:[0-9]+:[[:space:]]*#' || true
}

# The `uses:` lines that break the policy.
unpinned_uses() {
    all_uses "$@" | /usr/bin/grep -vE "$LOCAL_RE|$PINNED_RE|$RUST_TOOLCHAIN_RE" || true
}

test_every_action_is_pinned() {
    local found
    # Without these an empty, moved or unscanned directory would pass.
    found=$(all_uses "${SCANNED_DIRS[@]}")
    assert_contains "$found" "/.github/workflows/ci.yml:" "workflows are scanned"
    assert_contains "$found" "/.github/actions/setup-buildx-resilient/action.yml:" \
        "composite actions are scanned"
    assert_equals "" "$(unpinned_uses "${SCANNED_DIRS[@]}")" \
        "every action is pinned as @<40-hex> # vX.Y.Z"
}

SHA="11d5960a326750d5838078e36cf38b85af677262"

# What the guard says about a workflow holding this one line: "pinned",
# "violation", or "unseen" when it never recognised the line as a reference.
# "unseen" must stay distinct: the real check passes on it.
judge_line() {
    local dir="$TEST_TEMP_DIR/pin"
    /usr/bin/mkdir -p "$dir"
    /usr/bin/printf 'steps:\n%s\n' "$1" >"$dir/w.yml"
    if [ -z "$(all_uses "$dir")" ]; then
        /usr/bin/echo unseen
    elif [ -n "$(unpinned_uses "$dir")" ]; then
        /usr/bin/echo violation
    else
        /usr/bin/echo pinned
    fi
}

test_guard_accepts_pinned_forms() {
    local line verdict rejected=""
    for line in \
        "      - uses: actions/checkout@$SHA # v4.4.0" \
        "        uses: github/codeql-action/upload-sarif@$SHA # v4.39.7" \
        "        uses: ./.github/actions/setup-buildx-resilient" \
        "        uses: dtolnay/rust-toolchain@$SHA # stable branch"; do
        verdict=$(judge_line "$line")
        [ "$verdict" = pinned ] || rejected="$rejected|$verdict: $line"
    done
    assert_equals "" "$rejected" "correctly pinned lines pass"
}

test_guard_rejects_unpinned_forms() {
    local line verdict missed=""
    for line in \
        "      - uses: actions/checkout@v4" \
        "        uses: github/codeql-action/upload-sarif@v4" \
        "        uses: docker/login-action@main" \
        "        uses: actions/checkout" \
        "        uses: actions/checkout@${SHA:0:12} # v4.4.0" \
        "        uses: actions/checkout@$SHA" \
        "        uses: actions/checkout@$SHA # v4" \
        "        uses: actions/checkout@$SHA # stable branch" \
        "        uses: \"actions/checkout@v4\"" \
        "        uses: 'actions/checkout@v4'" \
        "        \"uses\": actions/checkout@v4" \
        "      - { name: x, uses: actions/checkout@v4 }" \
        "      - {uses: actions/checkout@v4}" \
        "      - {\"uses\":\"actions/checkout@v4\"}" \
        "      - { 'uses':actions/checkout@v4 }" \
        "      - ? uses" \
        "        uses: ./tools/my-action" \
        "        uses: ./.github/actions/../../tools/my-action" \
        "        uses: docker://alpine:3" \
        "        uses:"; do
        verdict=$(judge_line "$line")
        [ "$verdict" = violation ] || missed="$missed|$verdict: $line"
    done
    assert_equals "" "$missed" "unpinned or unrecognised lines are violations"
}

test_guard_reads_nested_yaml_files() {
    local dir="$TEST_TEMP_DIR/pin-nested"
    /usr/bin/mkdir -p "$dir/my-action"
    /usr/bin/printf '    - uses: actions/checkout@v4\n' >"$dir/my-action/action.yaml"
    assert_equals "$dir/my-action/action.yaml:1:    - uses: actions/checkout@v4" \
        "$(unpinned_uses "$dir")" "an unpinned action in a nested .yaml file is a violation"
}

test_guard_ignores_comments() {
    local dir="$TEST_TEMP_DIR/pin-comment"
    /usr/bin/mkdir -p "$dir"
    /usr/bin/printf '# uses: actions/checkout@v4\n' >"$dir/w.yml"
    assert_equals "" "$(all_uses "$dir")" "a commented-out uses: is not a reference"
}

run_test test_every_action_is_pinned "every action is pinned to a commit SHA with a version"
run_test test_guard_accepts_pinned_forms "the guard accepts pinned forms"
run_test test_guard_rejects_unpinned_forms "the guard rejects unpinned forms"
run_test test_guard_reads_nested_yaml_files "the guard reads nested .yaml files"
run_test test_guard_ignores_comments "the guard ignores comments"

generate_report
