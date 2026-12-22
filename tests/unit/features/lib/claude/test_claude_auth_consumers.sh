#!/usr/bin/env bash
# Unit tests for the consumers of the token claude-auth-refresh writes (#2011):
#   - the claude() wrapper and boot-time token capture in 95-claude-env.sh
#   - claude-acp-launch
# The refresh script itself is covered by test_claude_auth_refresh.sh.
#
# The live /dev/shm/anthropic-auth-token is this container's real token: every
# test points ANTHROPIC_AUTH_TOKEN_FILE (or a sed-rewritten copy) at scratch so
# nothing reads or writes the real file.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Claude Auth Token Consumer Tests"

CLAUDE_LIB_DIR="$PROJECT_ROOT/lib/features/lib/claude"
CLAUDE_ENV_SRC="$CLAUDE_LIB_DIR/95-claude-env.sh"
ACP_LAUNCH_SRC="$CLAUDE_LIB_DIR/claude-acp-launch"

TOKEN_REF="op://vault/anthropic/token"

# An ambient override would beat the sed-rewritten default path in the wrapper
# tests, which would then read (and print on failure) a real token file.
unset ANTHROPIC_AUTH_TOKEN_FILE

setup() {
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-claude-auth-consumers-$unique_id"
    mkdir -p "$TEST_TEMP_DIR/bin" "$TEST_TEMP_DIR/home/.claude"
}

teardown() {
    if [ -n "${TEST_TEMP_DIR:-}" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi
    unset TEST_TEMP_DIR 2>/dev/null || true
}

# ============================================================================
# claude() wrapper — refresh runs before the token is injected
# ============================================================================

test_wrapper_injects_refreshed_token() {
    local env_copy="$TEST_TEMP_DIR/95-claude-env.sh"
    command sed "s|/dev/shm/anthropic-auth-token|$TEST_TEMP_DIR/token|g" \
        "$CLAUDE_ENV_SRC" >"$env_copy"
    printf 'boot-key-2011' >"$TEST_TEMP_DIR/token"
    # Stub refresh: simulates a rotation landing in the token file.
    printf '#!/bin/bash\nprintf rotated-key-2011 >"%s/token"\n' "$TEST_TEMP_DIR" \
        >"$TEST_TEMP_DIR/bin/claude-auth-refresh"
    # Stub claude: report the token it was given.
    printf '#!/bin/bash\nprintf "%%s" "${ANTHROPIC_AUTH_TOKEN:-<none>}"\n' \
        >"$TEST_TEMP_DIR/bin/claude"
    chmod +x "$TEST_TEMP_DIR/bin/claude-auth-refresh" "$TEST_TEMP_DIR/bin/claude"

    local got
    got=$(env -u BASH_ENV -u ANTHROPIC_AUTH_TOKEN -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        /bin/bash -c '. "$1"; claude' _ "$env_copy")
    assert_equals "rotated-key-2011" "$got" \
        "claude() injects the token refreshed at start, not the boot-time copy"
}

# Wrapper argv skip: a lone --version/--help never reaches op. The refresh
# stub records each call so the skip is observed directly.
_wrapper_refresh_calls() {
    local env_copy="$TEST_TEMP_DIR/95-claude-env.sh"
    command sed "s|/dev/shm/anthropic-auth-token|$TEST_TEMP_DIR/token|g" \
        "$CLAUDE_ENV_SRC" >"$env_copy"
    printf 'boot-key-2014' >"$TEST_TEMP_DIR/token"
    printf '#!/bin/bash\necho x >>"%s/refresh.calls"\n' "$TEST_TEMP_DIR" \
        >"$TEST_TEMP_DIR/bin/claude-auth-refresh"
    printf '#!/bin/bash\nprintf "%%s" "${ANTHROPIC_AUTH_TOKEN:-<none>}"\n' \
        >"$TEST_TEMP_DIR/bin/claude"
    chmod +x "$TEST_TEMP_DIR/bin/claude-auth-refresh" "$TEST_TEMP_DIR/bin/claude"
    command rm -f "$TEST_TEMP_DIR/refresh.calls"
    WRAPPER_OUT=$(env -u BASH_ENV -u ANTHROPIC_AUTH_TOKEN -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        /bin/bash -c '. "$1"; shift; claude "$@"' _ "$env_copy" "$@")
    if [ -f "$TEST_TEMP_DIR/refresh.calls" ]; then
        command wc -l <"$TEST_TEMP_DIR/refresh.calls" | command tr -d ' '
    else
        printf 0
    fi
}

test_wrapper_skips_refresh_for_version_and_help() {
    local a
    for a in --version -v --help -h; do
        assert_equals "0" "$(_wrapper_refresh_calls "$a")" "claude $a skips the refresh"
    done
    # Not in $(...): WRAPPER_OUT must survive into this shell.
    _wrapper_refresh_calls --version >/dev/null
    assert_equals "boot-key-2014" "$WRAPPER_OUT" "claude --version still gets the token"
}

test_wrapper_refreshes_for_real_invocations() {
    assert_equals "1" "$(_wrapper_refresh_calls)" "bare claude refreshes"
    assert_equals "1" "$(_wrapper_refresh_calls --version extra)" \
        "--version with more args refreshes"
    assert_equals "1" "$(_wrapper_refresh_calls -p hello)" "claude -p refreshes"
}

test_wrapper_works_without_refresh_helper() {
    local env_copy="$TEST_TEMP_DIR/95-claude-env.sh"
    command sed "s|/dev/shm/anthropic-auth-token|$TEST_TEMP_DIR/token|g" \
        "$CLAUDE_ENV_SRC" >"$env_copy"
    printf 'boot-key-2011' >"$TEST_TEMP_DIR/token"
    printf '#!/bin/bash\nprintf "%%s" "${ANTHROPIC_AUTH_TOKEN:-<none>}"\n' \
        >"$TEST_TEMP_DIR/bin/claude"
    chmod +x "$TEST_TEMP_DIR/bin/claude"

    local got
    got=$(env -u BASH_ENV -u ANTHROPIC_AUTH_TOKEN -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        /bin/bash -c '. "$1"; claude' _ "$env_copy")
    assert_equals "boot-key-2011" "$got" \
        "claude() still injects the existing token when the helper is absent"
}

test_wrapper_runs_when_refresh_fails() {
    local env_copy="$TEST_TEMP_DIR/95-claude-env.sh"
    command sed "s|/dev/shm/anthropic-auth-token|$TEST_TEMP_DIR/token|g" \
        "$CLAUDE_ENV_SRC" >"$env_copy"
    printf 'boot-key-2011' >"$TEST_TEMP_DIR/token"
    printf '#!/bin/bash\nexit 1\n' >"$TEST_TEMP_DIR/bin/claude-auth-refresh"
    printf '#!/bin/bash\nprintf "%%s" "${ANTHROPIC_AUTH_TOKEN:-<none>}"\n' \
        >"$TEST_TEMP_DIR/bin/claude"
    chmod +x "$TEST_TEMP_DIR/bin/claude-auth-refresh" "$TEST_TEMP_DIR/bin/claude"

    local got
    got=$(env -u BASH_ENV -u ANTHROPIC_AUTH_TOKEN -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        /bin/bash -c 'set -e; . "$1"; claude' _ "$env_copy")
    assert_equals "boot-key-2011" "$got" \
        "claude() still starts (with the existing token) when the refresh helper fails, even under set -e"
}

test_wrapper_honors_token_file_override() {
    # The default path is rewritten to a scratch decoy, never the live token:
    # if the override were ignored the stub would report the decoy, not leak
    # this container's real key into the failure output.
    local env_copy="$TEST_TEMP_DIR/95-claude-env.sh"
    command sed "s|/dev/shm/anthropic-auth-token|$TEST_TEMP_DIR/default-token|g" \
        "$CLAUDE_ENV_SRC" >"$env_copy"
    printf 'default-path-key-2011' >"$TEST_TEMP_DIR/default-token"
    printf 'override-key-2011' >"$TEST_TEMP_DIR/token"
    printf '#!/bin/bash\nprintf "%%s" "${ANTHROPIC_AUTH_TOKEN:-<none>}"\n' \
        >"$TEST_TEMP_DIR/bin/claude"
    chmod +x "$TEST_TEMP_DIR/bin/claude"
    local got
    got=$(env -u BASH_ENV -u ANTHROPIC_AUTH_TOKEN -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" \
        /bin/bash -c '. "$1"; claude' _ "$env_copy")
    assert_equals "override-key-2011" "$got" \
        "claude() reads ANTHROPIC_AUTH_TOKEN_FILE, not the default path"
}

test_capture_writes_override_0600_and_unsets() {
    # Default path rewritten to a scratch decoy so a regression can never touch
    # the live token file.
    local env_copy="$TEST_TEMP_DIR/95-claude-env.sh"
    command sed "s|/dev/shm/anthropic-auth-token|$TEST_TEMP_DIR/default-token|g" \
        "$CLAUDE_ENV_SRC" >"$env_copy"
    # chmod is stubbed to a no-op so the 0600 mode below can only come from the
    # umask 077 the file is created under (the never-briefly-readable claim),
    # not from the chmod backstop.
    printf '#!/bin/bash\nexit 0\n' >"$TEST_TEMP_DIR/bin/chmod"
    command chmod +x "$TEST_TEMP_DIR/bin/chmod"
    local capture_value="captured-key-2011" out
    out=$(env -u BASH_ENV -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        ANTHROPIC_AUTH_TOKEN="$capture_value" \
        ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" \
        /bin/bash -c 'umask 022; . "$1"; printf "%s|%s" "${ANTHROPIC_AUTH_TOKEN-unset}" "$(umask)"' _ "$env_copy")
    assert_equals "captured-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "capture writes the env token to ANTHROPIC_AUTH_TOKEN_FILE"
    assert_equals "600" "$(command stat -c '%a' "$TEST_TEMP_DIR/token")" \
        "captured token file is created 600 by the umask alone (chmod stubbed out)"
    assert_file_not_exists "$TEST_TEMP_DIR/default-token" "default path untouched under the override"
    assert_equals "unset|0022" "$out" \
        "ANTHROPIC_AUTH_TOKEN is unset afterwards and the shell's umask is unchanged"
}

test_capture_tightens_existing_loose_file() {
    # umask only governs creation; an existing 0644 file is fixed by the chmod
    # backstop alone (real chmod here, unlike the umask test above).
    local env_copy="$TEST_TEMP_DIR/95-claude-env.sh"
    command sed "s|/dev/shm/anthropic-auth-token|$TEST_TEMP_DIR/default-token|g" \
        "$CLAUDE_ENV_SRC" >"$env_copy"
    printf 'old' >"$TEST_TEMP_DIR/token"
    command chmod 644 "$TEST_TEMP_DIR/token"
    local capture_value="captured-key-2011"
    env -u BASH_ENV -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        ANTHROPIC_AUTH_TOKEN="$capture_value" \
        ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" \
        /bin/bash -c '. "$1"' _ "$env_copy"
    assert_equals "captured-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "capture overwrites an existing token file"
    assert_equals "600" "$(command stat -c '%a' "$TEST_TEMP_DIR/token")" \
        "chmod backstop tightens a pre-existing 0644 file to 600"
}

test_capture_skipped_without_token() {
    local env_copy="$TEST_TEMP_DIR/95-claude-env.sh"
    command sed "s|/dev/shm/anthropic-auth-token|$TEST_TEMP_DIR/default-token|g" \
        "$CLAUDE_ENV_SRC" >"$env_copy"
    local rc=0
    env -u BASH_ENV -u OP_ANTHROPIC_AUTH_TOKEN_REF -u ANTHROPIC_AUTH_TOKEN \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" \
        /bin/bash -c '. "$1"' _ "$env_copy" || rc=$?
    assert_equals "0" "$rc" "sourcing with no token succeeds"
    assert_file_not_exists "$TEST_TEMP_DIR/token" "no token file created when ANTHROPIC_AUTH_TOKEN is unset"
    env -u BASH_ENV -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        ANTHROPIC_AUTH_TOKEN="" ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" \
        /bin/bash -c '. "$1"' _ "$env_copy" || true
    assert_file_not_exists "$TEST_TEMP_DIR/token" "no token file created when ANTHROPIC_AUTH_TOKEN is empty"
}

# ============================================================================
# claude-acp-launch
# ============================================================================

# Run a scratch copy of claude-acp-launch whose secrets-cache path points at
# scratch (the live cache must never be read), with a stub npx that reports the
# token it was handed. Extra env is passed as leading NAME=value args.
_run_acp() {
    command sed "s|/dev/shm/op-secrets-cache|$TEST_TEMP_DIR/op-secrets-cache|" \
        "$ACP_LAUNCH_SRC" >"$TEST_TEMP_DIR/claude-acp-launch"
    printf '#!/bin/bash\nprintf "%%s" "${ANTHROPIC_AUTH_TOKEN:-<none>}"\n' \
        >"$TEST_TEMP_DIR/bin/npx"
    chmod +x "$TEST_TEMP_DIR/bin/npx"
    env -u BASH_ENV -u ANTHROPIC_AUTH_TOKEN -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" \
        ANTHROPIC_BASE_URL="https://proxy.example.test" ANTHROPIC_MODEL="test-model" \
        "$@" /bin/bash "$TEST_TEMP_DIR/claude-acp-launch"
}

_stub_rotating_refresh() {
    printf '#!/bin/bash\nprintf rotated-key-2011 >"%s/token"\n' "$TEST_TEMP_DIR" \
        >"$TEST_TEMP_DIR/bin/claude-auth-refresh"
    chmod +x "$TEST_TEMP_DIR/bin/claude-auth-refresh"
}

test_acp_launch_forwards_refreshed_token() {
    printf 'boot-key-2011' >"$TEST_TEMP_DIR/token"
    _stub_rotating_refresh
    local got
    got=$(_run_acp OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF")
    assert_equals "rotated-key-2011" "$got" \
        "claude-acp-launch forwards the token refreshed at start"
}

test_acp_launch_file_beats_stale_env_with_ref() {
    printf 'boot-key-2011' >"$TEST_TEMP_DIR/token"
    _stub_rotating_refresh
    local got
    local stale="stale-env-key-2011"
    got=$(_run_acp OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" ANTHROPIC_AUTH_TOKEN="$stale")
    assert_equals "rotated-key-2011" "$got" \
        "with a ref, the refreshed file wins over an inherited pre-rotation env token"
}

test_acp_launch_survives_failing_refresh() {
    printf 'boot-key-2011' >"$TEST_TEMP_DIR/token"
    printf '#!/bin/bash\nexit 1\n' >"$TEST_TEMP_DIR/bin/claude-auth-refresh"
    chmod +x "$TEST_TEMP_DIR/bin/claude-auth-refresh"
    local got rc=0
    got=$(_run_acp OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF") || rc=$?
    assert_equals "0" "$rc" "claude-acp-launch (set -e) still execs when the refresh helper fails"
    assert_equals "boot-key-2011" "$got" "the existing token is forwarded after a failed refresh"
}

test_acp_launch_without_refresh_helper() {
    printf 'boot-key-2011' >"$TEST_TEMP_DIR/token"
    local got rc=0
    got=$(_run_acp OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF") || rc=$?
    assert_equals "0" "$rc" "claude-acp-launch execs when claude-auth-refresh is not installed"
    assert_equals "boot-key-2011" "$got" "the existing token is forwarded without the helper"
}

test_acp_launch_env_wins_without_ref() {
    printf 'file-key-2011' >"$TEST_TEMP_DIR/token"
    local got
    local env_value="env-key-2011"
    got=$(_run_acp ANTHROPIC_AUTH_TOKEN="$env_value")
    assert_equals "env-key-2011" "$got" \
        "without a ref, an explicit env token is still preferred (pre-#2011 behavior)"
}

run_test test_wrapper_skips_refresh_for_version_and_help "claude() skips the refresh for a lone --version/--help"
run_test test_wrapper_refreshes_for_real_invocations "claude() refreshes for every other invocation"
run_test test_wrapper_injects_refreshed_token "claude() injects the token refreshed at start"
run_test test_wrapper_works_without_refresh_helper "claude() works when the refresh helper is absent"
run_test test_capture_writes_override_0600_and_unsets "boot capture honors the override, mode 600, unsets env, keeps umask"
run_test test_capture_tightens_existing_loose_file "boot capture tightens an existing 0644 token file"
run_test test_capture_skipped_without_token "boot capture writes nothing without a token"
run_test test_wrapper_runs_when_refresh_fails "claude() runs when the refresh helper fails"
run_test test_wrapper_honors_token_file_override "claude() honors ANTHROPIC_AUTH_TOKEN_FILE"
run_test test_acp_launch_forwards_refreshed_token "claude-acp-launch forwards the refreshed token"
run_test test_acp_launch_file_beats_stale_env_with_ref "claude-acp-launch prefers the refreshed file over a stale env token"
run_test test_acp_launch_survives_failing_refresh "claude-acp-launch survives a failing refresh helper"
run_test test_acp_launch_without_refresh_helper "claude-acp-launch works without the refresh helper"
run_test test_acp_launch_env_wins_without_ref "claude-acp-launch keeps env-first without a ref"

generate_report
