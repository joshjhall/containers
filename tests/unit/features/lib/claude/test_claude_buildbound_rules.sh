#!/usr/bin/env bash
# Unit tests for install_buildbound_rules in
# lib/features/lib/claude/claude-skills-lib.sh (the `dk leaked` rule, #2011)

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Claude Build-bound Rules Tests"

CLAUDE_SKILLS_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-skills-lib.sh"
RULE_TEMPLATE="$PROJECT_ROOT/lib/features/templates/claude/rules/drumknott-leaked-credentials.md"

setup() {
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-claude-buildbound-rules-$unique_id"
    mkdir -p "$TEST_TEMP_DIR/bin" "$TEST_TEMP_DIR/home/.claude"
}

teardown() {
    if [ -n "${TEST_TEMP_DIR:-}" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi
    unset TEST_TEMP_DIR 2>/dev/null || true
}

# ============================================================================
# install_buildbound_rules — the dk leaked rule
# ============================================================================

# Run install_buildbound_rules against scratch dirs. Extra env is passed as
# leading NAME=value args; PATH excludes ~/.local/bin so the host's dk is unseen.
_run_rules_install() {
    local refresh="$1"
    shift
    env -u BASH_ENV -u DRUMKNOTT_IN_CONTAINER \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        TEMPLATES_DIR="$PROJECT_ROOT/lib/features/templates/claude" \
        CLAUDE_DIR="$TEST_TEMP_DIR/home/.claude" \
        REFRESH_MODE="$refresh" \
        "$@" \
        /bin/bash -c '. "$1"; install_buildbound_rules' _ "$CLAUDE_SKILLS_LIB"
}

test_rule_template_content() {
    assert_file_exists "$RULE_TEMPLATE" "dk leaked rule template exists"
    assert_file_contains "$RULE_TEMPLATE" "| dk leaked" "rule pipes the value on stdin"
    assert_file_contains "$RULE_TEMPLATE" "Never pass it as a command-line" "rule forbids argv"
    assert_file_contains "$RULE_TEMPLATE" "Never repeat the value" "rule forbids repeating the value"
    # Each exit code anchored to its own row AND its meaning, so a swapped
    # mapping or a stray "| 1 " elsewhere cannot satisfy it.
    assert_file_contains "$RULE_TEMPLATE" '^| 0  *| Matched; rotation requested' "exit 0 = rotation requested"
    assert_file_contains "$RULE_TEMPLATE" '^| 1  *| Not a credential dk holds' "exit 1 = not held"
    assert_file_contains "$RULE_TEMPLATE" "^| 3  *| Matched, but rotation can't be requested" "exit 3 = can't request"
    assert_file_contains "$RULE_TEMPLATE" '^| 75  *| The profile is locked' "exit 75 = locked"
}

test_rule_installed_under_drumknott() {
    _run_rules_install false DRUMKNOTT_IN_CONTAINER=1 >/dev/null
    assert_file_exists "$TEST_TEMP_DIR/home/.claude/rules/drumknott-leaked-credentials.md" \
        "rule installed when DRUMKNOTT_IN_CONTAINER=1"
}

test_rule_installed_when_dk_on_path() {
    printf '#!/bin/bash\nexit 0\n' >"$TEST_TEMP_DIR/bin/dk"
    chmod +x "$TEST_TEMP_DIR/bin/dk"
    _run_rules_install false >/dev/null
    assert_file_exists "$TEST_TEMP_DIR/home/.claude/rules/drumknott-leaked-credentials.md" \
        "rule installed when dk is on PATH"
}

test_rule_skipped_without_drumknott() {
    _run_rules_install false >/dev/null
    assert_file_not_exists "$TEST_TEMP_DIR/home/.claude/rules/drumknott-leaked-credentials.md" \
        "rule not installed without drumknott"
}

test_rule_absent_only_and_refresh() {
    local target="$TEST_TEMP_DIR/home/.claude/rules/drumknott-leaked-credentials.md"
    mkdir -p "$(dirname "$target")"
    printf 'user edit\n' >"$target"
    _run_rules_install false DRUMKNOTT_IN_CONTAINER=1 >/dev/null
    assert_equals "user edit" "$(command cat "$target")" "existing rule not clobbered"
    _run_rules_install true DRUMKNOTT_IN_CONTAINER=1 >/dev/null
    assert_file_contains "$target" "dk leaked" "--refresh rewrites the rule"
}

test_rules_called_from_skills_install() {
    assert_file_contains "$CLAUDE_SKILLS_LIB" "^    install_buildbound_rules$" \
        "install_buildbound_skills calls install_buildbound_rules"
}

run_test test_rule_template_content "dk leaked rule template content"
run_test test_rule_installed_under_drumknott "dk leaked rule installed under DRUMKNOTT_IN_CONTAINER=1"
run_test test_rule_installed_when_dk_on_path "dk leaked rule installed when dk is on PATH"
run_test test_rule_skipped_without_drumknott "dk leaked rule skipped without drumknott"
run_test test_rule_absent_only_and_refresh "dk leaked rule is absent-only; --refresh rewrites"
run_test test_rules_called_from_skills_install "install_buildbound_skills wires in the rules install"

# Generate test report
generate_report
