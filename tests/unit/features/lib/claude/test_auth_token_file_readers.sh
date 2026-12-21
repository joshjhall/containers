#!/usr/bin/env bash
# Behavioural tests for the Anthropic token-file readers outside claude-mcp-lib
# (#2019): the 90-claude-auth-check.sh prompt hook and the Zed agent bootstrap
# (zed-agent-config-first-startup.sh). Both must read the token file through
# ${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}, the override the
# writer (95-claude-env.sh, claude-auth-refresh) and claude-mcp-lib.sh use.
#
# /dev/shm/anthropic-auth-token is this container's live token and
# /dev/shm/op-secrets-cache its live secrets cache: every case points the
# override at scratch and runs in a clean env, so neither can decide a result.
# Each override case is also run against a sed mutant of a mktemp copy that
# reads the hard-coded path, to prove the assertion discriminates.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "Anthropic token-file readers honour ANTHROPIC_AUTH_TOKEN_FILE (#2019)"

AUTH_CHECK_SRC="$PROJECT_ROOT/lib/features/lib/claude/90-claude-auth-check.sh"
ZED_SRC="$PROJECT_ROOT/lib/features/lib/dev-tools/zed-agent-config-first-startup.sh"

setup() {
    TEST_TEMP_DIR="$TEST_SCRATCH_BASE/token-readers-$$-$RANDOM"
    command mkdir -p "$TEST_TEMP_DIR/home" "$TEST_TEMP_DIR/bin"
    # The prompt hook backgrounds `claude-setup` on detection; a no-op stub
    # keeps the real one from running.
    printf '#!/bin/bash\nexit 0\n' >"$TEST_TEMP_DIR/bin/claude-setup"
    # The Zed bootstrap's guard 1 needs an executable wrapper.
    printf '#!/bin/bash\nexit 0\n' >"$TEST_TEMP_DIR/bin/claude-acp-launch"
    command chmod +x "$TEST_TEMP_DIR/bin/claude-setup" "$TEST_TEMP_DIR/bin/claude-acp-launch"
    printf 'sk-scratch' >"$TEST_TEMP_DIR/token"
    : >"$TEST_TEMP_DIR/empty-token"
    AUTH_CHECK="$AUTH_CHECK_SRC"
    ZED_SCRIPT=$(_zed_copy "$ZED_SRC")
}

teardown() {
    command rm -rf "${TEST_TEMP_DIR:-}" 2>/dev/null || true
}

# A copy of the Zed bootstrap ($1) with its wrapper and op-secrets-cache paths
# moved to scratch (the cache path does not exist), so guard 1 passes and the
# live cache can't report credentials. Prints the copy's path.
_zed_copy() {
    local out
    out=$(command mktemp "$TEST_TEMP_DIR/zed.XXXXXX")
    command sed -e "s|^WRAPPER=.*|WRAPPER=\"$TEST_TEMP_DIR/bin/claude-acp-launch\"|" \
        -e "s|^OP_CACHE=.*|OP_CACHE=\"$TEST_TEMP_DIR/no-op-cache\"|" "$1" >"$out"
    printf '%s\n' "$out"
}

# Run the prompt check once in an interactive, clean shell. $1 is the token-file
# override. The counter is primed so this single call is the 5th prompt.
_auth_check() {
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR/home" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        ANTHROPIC_AUTH_TOKEN_FILE="$1" \
        bash --norc --noprofile -i -c \
        '. "$1"; __CLAUDE_AUTH_CHECK_COUNTER=4; __claude_auth_prompt_check' _ "$AUTH_CHECK" 2>/dev/null
}

# Run the Zed bootstrap in a clean env with a fresh scratch HOME. $1 is the
# token-file override.
_zed() {
    command rm -rf "$TEST_TEMP_DIR/home/.config"
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR/home" PATH="/usr/bin:/bin" \
        ANTHROPIC_AUTH_TOKEN_FILE="$1" bash "$ZED_SCRIPT" 2>&1
}

_zed_agent() {
    local f="$TEST_TEMP_DIR/home/.config/zed/settings.json"
    [ -f "$f" ] || return 0
    command jq -r '.agent_servers["Claude Code (container)"].command // empty' "$f"
}

# A sed mutant ($1) of a mktemp copy of $2. Fails the test (and returns 1) when
# the expression changes nothing or the copy no longer parses, so a stale
# mutation can't pass vacuously. Prints the mutant's path.
_mutant() {
    local m
    m=$(command mktemp "$TEST_TEMP_DIR/mutant.XXXXXX")
    if ! command sed -e "$1" "$2" >"$m" || command cmp -s "$2" "$m"; then
        assert_equals "" "mutation did not apply: $1" "mutation applies"
        return 1
    fi
    if ! command bash -n "$m" 2>/dev/null; then
        assert_equals "" "mutant does not parse: $1" "mutant is valid bash"
        return 1
    fi
    printf '%s\n' "$m"
}

# shellcheck disable=SC2016  # the literal expansion is the pattern
REVERT_OVERRIDE='s|"\${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}"|"/dev/shm/anthropic-auth-token"|'

DETECTED="Token authentication detected"

test_auth_check_override_detects() {
    assert_contains "$(_auth_check "$TEST_TEMP_DIR/token")" "$DETECTED" \
        "Non-empty override file triggers token setup"
}

test_auth_check_override_missing_or_empty() {
    assert_not_contains "$(_auth_check "$TEST_TEMP_DIR/no-token")" "Running setup" \
        "Missing override file: no setup"
    assert_not_contains "$(_auth_check "$TEST_TEMP_DIR/empty-token")" "Running setup" \
        "Empty override file is no token (-s, not -e)"
}

test_auth_check_default_and_mutant() {
    # shellcheck disable=SC2016  # literal expansion is the expected text
    assert_file_contains "$AUTH_CHECK_SRC" '-s "${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}"' \
        "Default token path unchanged"

    # The contract is "override set -> detected, override missing -> not". The
    # mutant answers both the same way (detected on a host with the real /dev/shm
    # file, not on one without), so the pair can never match the contract.
    local with without
    AUTH_CHECK=$(_mutant "$REVERT_OVERRIDE" "$AUTH_CHECK_SRC") || return
    with=$(_auth_check "$TEST_TEMP_DIR/token")
    without=$(_auth_check "$TEST_TEMP_DIR/no-token")
    assert_not_equals "1|0" "$(_has_detected "$with")|$(_has_detected "$without")" \
        "Mutant (override ignored) is caught"

    # Mutant: -e for -s, so an empty override file counts as a token.
    AUTH_CHECK=$(_mutant 's/\[ -s "\${ANTHROPIC_AUTH_TOKEN_FILE/[ -e "${ANTHROPIC_AUTH_TOKEN_FILE/' "$AUTH_CHECK_SRC") || return
    assert_contains "$(_auth_check "$TEST_TEMP_DIR/empty-token")" "$DETECTED" "Mutant (-e for -s) is caught"
}

_has_detected() {
    case "$1" in *"$DETECTED"*) echo 1 ;; *) echo 0 ;; esac
}

test_zed_override_writes_agent() {
    local out
    out=$(_zed "$TEST_TEMP_DIR/token")
    assert_contains "$out" "wrote" "Override file counts as credentials"
    assert_equals "$TEST_TEMP_DIR/bin/claude-acp-launch" "$(_zed_agent)" "Agent entry points at the wrapper"
}

test_zed_override_missing_or_empty() {
    assert_contains "$(_zed "$TEST_TEMP_DIR/no-token")" "no Anthropic credentials detected" \
        "Missing override file: no credentials"
    assert_equals "" "$(_zed_agent)" "Missing override file: no settings written"
    assert_contains "$(_zed "$TEST_TEMP_DIR/empty-token")" "no Anthropic credentials detected" \
        "Empty override file: no credentials"
    assert_equals "" "$(_zed_agent)" "Empty override file: no settings written"
}

test_zed_default_and_mutant() {
    # shellcheck disable=SC2016  # literal expansion is the expected text
    assert_file_contains "$ZED_SRC" 'TOKEN_FILE="${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}"' \
        "Default token path unchanged"

    local m with without
    m=$(_mutant "$REVERT_OVERRIDE" "$ZED_SRC") || return
    ZED_SCRIPT=$(_zed_copy "$m")
    _zed "$TEST_TEMP_DIR/token" >/dev/null
    with=$(_zed_agent)
    _zed "$TEST_TEMP_DIR/no-token" >/dev/null
    without=$(_zed_agent)
    assert_not_equals "$TEST_TEMP_DIR/bin/claude-acp-launch|" "$with|$without" \
        "Mutant (override ignored) is caught"
}

# An override set to the empty string must fall back to the default path (`:-`,
# not `-`). The default is sed-moved to a scratch token on a copy, so the live
# /dev/shm file is never read; the `-` mutant then reads "" and finds nothing.
# shellcheck disable=SC2016  # the literal expansion is the pattern
DEFAULT_TO_SCRATCH='s|ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token|ANTHROPIC_AUTH_TOKEN_FILE:-__SCRATCH_TOKEN__|'

test_empty_override_falls_back_to_default() {
    local expr="${DEFAULT_TO_SCRATCH/__SCRATCH_TOKEN__/$TEST_TEMP_DIR/token}" m
    AUTH_CHECK=$(_mutant "$expr" "$AUTH_CHECK_SRC") || return
    assert_contains "$(_auth_check "")" "$DETECTED" "auth-check: empty override falls back to the default path"
    m=$(_mutant "$expr" "$ZED_SRC") || return
    ZED_SCRIPT=$(_zed_copy "$m")
    _zed "" >/dev/null
    assert_equals "$TEST_TEMP_DIR/bin/claude-acp-launch" "$(_zed_agent)" "zed: empty override falls back to the default path"

    # Mutant: `-` for `:-`, so an empty override no longer falls back.
    AUTH_CHECK=$(_mutant "$expr" "$AUTH_CHECK_SRC") || return
    AUTH_CHECK=$(_mutant 's|ANTHROPIC_AUTH_TOKEN_FILE:-|ANTHROPIC_AUTH_TOKEN_FILE-|' "$AUTH_CHECK") || return
    assert_not_contains "$(_auth_check "")" "Running setup" "auth-check: mutant (- for :-) is caught"
    m=$(_mutant 's|ANTHROPIC_AUTH_TOKEN_FILE:-|ANTHROPIC_AUTH_TOKEN_FILE-|' "$m") || return
    ZED_SCRIPT=$(_zed_copy "$m")
    _zed "" >/dev/null
    assert_equals "" "$(_zed_agent)" "zed: mutant (- for :-) is caught"
}

run_test test_auth_check_override_detects "90-claude-auth-check: override file triggers token setup"
run_test test_auth_check_override_missing_or_empty "90-claude-auth-check: missing/empty override file is no token"
run_test test_auth_check_default_and_mutant "90-claude-auth-check: default path unchanged, mutants caught"
run_test test_zed_override_writes_agent "zed-agent-config: override file counts as credentials"
run_test test_zed_override_missing_or_empty "zed-agent-config: missing/empty override file is no credentials"
run_test test_zed_default_and_mutant "zed-agent-config: default path unchanged, mutant caught"
run_test test_empty_override_falls_back_to_default "both readers: empty override falls back to the default path"

generate_report
