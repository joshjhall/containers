#!/usr/bin/env bash
# Unit tests for credential-rotation support (#2011):
#   - lib/features/lib/claude/claude-auth-refresh (per-start token re-resolve)
#   - the claude() wrapper in 95-claude-env.sh and claude-acp-launch calling it
#   - install_buildbound_rules in claude-skills-lib.sh (the `dk leaked` rule)
#
# The live /dev/shm/anthropic-auth-token is this container's real token: every
# test points ANTHROPIC_AUTH_TOKEN_FILE (or a sed-rewritten copy) at scratch and
# runs with ANTHROPIC_AUTH_TOKEN unset so nothing reads or writes the real file.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Claude Auth Token Refresh + dk leaked Rule Tests"

CLAUDE_LIB_DIR="$PROJECT_ROOT/lib/features/lib/claude"
REFRESH_BIN="$CLAUDE_LIB_DIR/claude-auth-refresh"
CLAUDE_ENV_SRC="$CLAUDE_LIB_DIR/95-claude-env.sh"
ACP_LAUNCH_SRC="$CLAUDE_LIB_DIR/claude-acp-launch"
CLAUDE_SKILLS_LIB="$CLAUDE_LIB_DIR/claude-skills-lib.sh"
SETUP_SRC="$PROJECT_ROOT/lib/features/claude-code-setup.sh"
RULE_TEMPLATE="$PROJECT_ROOT/lib/features/templates/claude/rules/drumknott-leaked-credentials.md"

TOKEN_REF="op://vault/anthropic/token"

setup() {
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-claude-auth-refresh-$unique_id"
    mkdir -p "$TEST_TEMP_DIR/bin" "$TEST_TEMP_DIR/home/.claude"
}

teardown() {
    if [ -n "${TEST_TEMP_DIR:-}" ]; then
        command rm -rf "$TEST_TEMP_DIR"
    fi
    unset TEST_TEMP_DIR 2>/dev/null || true
}

# Stub op: records each call, then `op read` prints $1 and exits $2.
_stub_op() {
    local value="$1" rc="$2"
    printf '#!/bin/bash
echo "$*" >>"%s/op.calls"
[ "$1" = read ] || exit 1
printf %%s "%s"
exit %s
' "$TEST_TEMP_DIR" "$value" "$rc" >"$TEST_TEMP_DIR/bin/op"
    chmod +x "$TEST_TEMP_DIR/bin/op"
}

# Run claude-auth-refresh with a scratch token file and a PATH of the stub dir
# + system dirs (no dk). BASH_ENV is cleared because this image's /etc/bash_env
# rebuilds PATH and would drop the stub; the ambient ANTHROPIC_AUTH_TOKEN and
# OP_ANTHROPIC_AUTH_TOKEN_REF (set in a live devcontainer) are cleared so only
# what a test passes reaches the script. $TOOLS_PATH overrides the system dirs.
# The fresh-skip is off (MIN_AGE=0) because every test writes its token file
# just before refreshing; throttle tests pass their own MIN_AGE after it.
# Sets REFRESH_RC and REFRESH_OUT (combined stdout+stderr). Not meant to be
# called inside $(...), which would lose both.
_run_refresh() {
    REFRESH_RC=0
    REFRESH_OUT=$(env -u BASH_ENV -u ANTHROPIC_AUTH_TOKEN -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:${TOOLS_PATH:-/usr/bin:/bin}" \
        ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" \
        CLAUDE_AUTH_REFRESH_MIN_AGE=0 \
        "$@" /bin/bash "$REFRESH_BIN" 2>&1) || REFRESH_RC=$?
}

# ============================================================================
# claude-auth-refresh
# ============================================================================

test_refresh_replaces_rotated_token() {
    printf 'old-key-2011' >"$TEST_TEMP_DIR/token"
    _stub_op "new-key-2011" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    local out="$REFRESH_OUT"
    assert_equals "0" "$REFRESH_RC" "refresh exits 0"
    assert_equals "new-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "rotated value replaces the boot-time copy"
    assert_equals "600" "$(command stat -c '%a' "$TEST_TEMP_DIR/token")" \
        "token file is mode 600"
    assert_not_contains "$out" "new-key-2011" "value never printed"
    assert_equals "read $TOKEN_REF" "$(command cat "$TEST_TEMP_DIR/op.calls")" \
        "op read called once with the ref"
    # No temp file left behind next to the token
    assert_equals "" "$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name '.anthropic-auth-token.*')" \
        "atomic-rename temp file cleaned up"
}

test_refresh_strips_trailing_newline() {
    # Real `op read` ends its output with a newline; the stored token must not.
    printf '#!/bin/bash\nprintf "nl-key-2011\\n"\n' >"$TEST_TEMP_DIR/bin/op"
    chmod +x "$TEST_TEMP_DIR/bin/op"
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "11" "$(command wc -c <"$TEST_TEMP_DIR/token" | command tr -d ' ')" \
        "stored token is exactly the 11-byte value, without the trailing newline"
}

test_refresh_creates_missing_token_file() {
    _stub_op "first-key-2011" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "first-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "token file created when absent"
}

test_refresh_keeps_token_when_op_fails() {
    printf 'old-key-2011' >"$TEST_TEMP_DIR/token"
    _stub_op "partial" 1
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_VERBOSE=1
    local out="$REFRESH_OUT"
    assert_equals "0" "$REFRESH_RC" "refresh exits 0 when op read fails"
    assert_equals "old-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "failed op read keeps the existing token"
    assert_contains "$out" "keeping existing token" "verbose mode explains the fallback"
}

test_refresh_keeps_token_when_op_empty() {
    printf 'old-key-2011' >"$TEST_TEMP_DIR/token"
    _stub_op "" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "0" "$REFRESH_RC" "refresh exits 0 on empty op output"
    assert_equals "old-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "empty op output keeps the existing token"
}

test_refresh_noop_without_ref() {
    printf 'static-key-2011' >"$TEST_TEMP_DIR/token"
    _stub_op "should-not-be-used" 0
    local out
    _run_refresh
    out="$REFRESH_OUT"
    assert_equals "0" "$REFRESH_RC" "refresh exits 0 without a ref"
    assert_equals "" "$out" "silent by default"
    assert_file_not_exists "$TEST_TEMP_DIR/op.calls" "op never invoked without a ref"
    assert_equals "static-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "static token untouched"
}

test_refresh_noop_without_op() {
    printf 'old-key-2011' >"$TEST_TEMP_DIR/token"
    # No op stub, and the system dirs replaced by a tools dir holding only what
    # the script needs: the image's real op in /usr/bin is out of reach.
    local tools="$TEST_TEMP_DIR/tools" t
    mkdir -p "$tools"
    for t in bash cat dirname mktemp chmod mv rm timeout; do
        ln -s "$(command -v "$t")" "$tools/$t"
    done
    TOOLS_PATH="$tools" _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "0" "$REFRESH_RC" "refresh exits 0 without op"
    assert_equals "old-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "token untouched without op"
}

test_refresh_times_out_hung_op() {
    printf 'old-key-2011' >"$TEST_TEMP_DIR/token"
    printf '#!/bin/bash\nsleep 30\nprintf late-key\n' >"$TEST_TEMP_DIR/bin/op"
    chmod +x "$TEST_TEMP_DIR/bin/op"
    local t0 t1
    t0=$(command date +%s)
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_TIMEOUT=1
    t1=$(command date +%s)
    assert_equals "0" "$REFRESH_RC" "refresh exits 0 when op hangs"
    assert_equals "old-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "hung op keeps the existing token"
    if [ $((t1 - t0)) -lt 10 ]; then
        pass_test "refresh returned in $((t1 - t0))s (timeout 1s), not after op's 30s"
    else
        fail_test "refresh took $((t1 - t0))s; the timeout did not bound op read"
    fi
}

test_refresh_keeps_token_in_unwritable_dir() {
    local ro="$TEST_TEMP_DIR/ro"
    mkdir -p "$ro"
    printf 'old-key-2011' >"$ro/token"
    command chmod 555 "$ro"
    if [ -w "$ro" ]; then
        command chmod 755 "$ro"
        skip_test "running as root: a 555 dir is still writable"
        return
    fi
    _stub_op "new-key-2011" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" ANTHROPIC_AUTH_TOKEN_FILE="$ro/token"
    command chmod 755 "$ro"
    assert_equals "0" "$REFRESH_RC" "refresh exits 0 when the token dir is unwritable"
    assert_equals "old-key-2011" "$(command cat "$ro/token")" \
        "unwritable dir keeps the existing token"
    assert_equals "" "$(command find "$ro" -name '.anthropic-auth-token.*')" \
        "no temp file left behind"
}

# A tools dir with exactly what the script needs MINUS `timeout`, so the
# unbounded `op read` fallback branch is the one that runs.
_tools_without_timeout() {
    local tools="$TEST_TEMP_DIR/tools-no-timeout" t
    mkdir -p "$tools"
    for t in bash cat dirname mktemp chmod mv rm; do
        ln -s "$(command -v "$t")" "$tools/$t"
    done
    printf '%s' "$tools"
}

test_refresh_without_timeout_binary() {
    printf 'old-key-2011' >"$TEST_TEMP_DIR/token"
    _stub_op "no-timeout-key-2011" 0
    local tools
    tools=$(_tools_without_timeout)
    TOOLS_PATH="$tools" _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "0" "$REFRESH_RC" "refresh exits 0 without a timeout binary"
    assert_equals "no-timeout-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "fallback op read (no timeout) still refreshes the token"
    assert_equals "read $TOKEN_REF" "$(command cat "$TEST_TEMP_DIR/op.calls")" \
        "op called directly, not through timeout"
}

test_refresh_without_timeout_keeps_token_on_failure() {
    printf 'old-key-2011' >"$TEST_TEMP_DIR/token"
    _stub_op "partial" 1
    local tools
    tools=$(_tools_without_timeout)
    TOOLS_PATH="$tools" _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "0" "$REFRESH_RC" "refresh exits 0 when the fallback op read fails"
    assert_equals "old-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "failed fallback op read keeps the existing token"
}

test_refresh_silent_under_xtrace() {
    _stub_op "traced-key-2011" 0
    local out
    out=$(env -u BASH_ENV -u ANTHROPIC_AUTH_TOKEN -u OP_ANTHROPIC_AUTH_TOKEN_REF \
        PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" \
        OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=0 \
        /bin/bash -x "$REFRESH_BIN" 2>&1) || true
    assert_equals "traced-key-2011" "$(command cat "$TEST_TEMP_DIR/token")" \
        "refresh still works under bash -x"
    assert_not_contains "$out" "traced-key-2011" "bash -x does not echo the value"
}

# ============================================================================
# claude-auth-refresh throttling (#2014)
# ============================================================================

_op_calls() {
    if [ -f "$TEST_TEMP_DIR/op.calls" ]; then
        command wc -l <"$TEST_TEMP_DIR/op.calls" | command tr -d ' '
    else
        printf 0
    fi
}

# _mark [AGE] - token file + refresh marker as a successful refresh leaves
# them; AGE (a touch -d spec) backdates both together.
_mark() {
    printf 'refreshed-key-2014' >"$TEST_TEMP_DIR/token"
    printf 'stamp\n' >"$TEST_TEMP_DIR/token.refreshed"
    if [ -n "${1:-}" ]; then
        command touch -d "$1" "$TEST_TEMP_DIR/token" "$TEST_TEMP_DIR/token.refreshed"
    fi
}

test_refresh_skips_fresh_token() {
    _mark
    _stub_op "new-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=60
    assert_equals "0" "$REFRESH_RC" "refresh exits 0 on the fresh-skip"
    assert_equals "0" "$(_op_calls)" "op not invoked within MIN_AGE of the last refresh"
    assert_equals "refreshed-key-2014" "$(command cat "$TEST_TEMP_DIR/token")" \
        "fresh token kept as-is"
    # Default MIN_AGE (unset -> 60) skips too.
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=
    assert_equals "0" "$(_op_calls)" "default MIN_AGE also skips a just-written token"
}

test_refresh_runs_when_token_old() {
    _mark '-120 seconds'
    _stub_op "new-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=60
    assert_equals "1" "$(_op_calls)" "op invoked once the last refresh is older than MIN_AGE"
    assert_equals "new-key-2014" "$(command cat "$TEST_TEMP_DIR/token")" \
        "stale token replaced"
    local mark="$TEST_TEMP_DIR/token.refreshed"
    assert_equals "600" "$(command stat -c '%a' "$mark")" "success writes a mode-600 marker"
    assert_not_contains "$(command cat "$mark")" "new-key-2014" "marker holds no token material"
    # A second start right after is now inside the fresh window.
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=60
    assert_equals "1" "$(_op_calls)" "second refresh inside the fresh window skips op"
}

test_refresh_runs_when_token_mtime_in_future() {
    _mark '+1 hour'
    _stub_op "new-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=60
    assert_equals "1" "$(_op_calls)" "a future mtime (clock skew) is stale, not fresh"
    assert_equals "new-key-2014" "$(command cat "$TEST_TEMP_DIR/token")" \
        "skewed token replaced"
}

test_refresh_runs_when_token_rewritten_after_refresh() {
    # The shell-start capture (or claude-setup) may rewrite the token with an
    # older inherited key right after a refresh. The token's own fresh mtime
    # must not count as a refresh, or that stale key would be used.
    _mark '-10 seconds'
    printf 'stale-inherited-key' >"$TEST_TEMP_DIR/token"
    _stub_op "vault-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=60
    assert_equals "1" "$(_op_calls)" "a token rewritten after the refresh is re-resolved"
    assert_equals "vault-key-2014" "$(command cat "$TEST_TEMP_DIR/token")" \
        "stale rewritten key replaced by the vault key"
}

test_refresh_runs_without_marker() {
    # A just-written token with no refresh marker (boot capture) is not fresh.
    printf 'boot-key-2014' >"$TEST_TEMP_DIR/token"
    _stub_op "vault-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=60
    assert_equals "1" "$(_op_calls)" "no marker means no fresh-skip"
}

test_refresh_ignores_symlinked_marker() {
    printf 'old-key-2014' >"$TEST_TEMP_DIR/token"
    command touch -d '-10 seconds' "$TEST_TEMP_DIR/token"
    printf 'x' >"$TEST_TEMP_DIR/decoy"
    ln -s "$TEST_TEMP_DIR/decoy" "$TEST_TEMP_DIR/token.refreshed"
    _stub_op "vault-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=60
    assert_equals "1" "$(_op_calls)" "a symlinked marker is ignored"
    if [ -L "$TEST_TEMP_DIR/token.refreshed" ]; then
        fail_test "marker path is still the planted symlink"
    else
        pass_test "marker path replaced by a regular file"
    fi
    assert_equals "x" "$(command cat "$TEST_TEMP_DIR/decoy")" "marker write does not follow the symlink"
}

test_refresh_backs_off_after_failure() {
    printf 'old-key-2014' >"$TEST_TEMP_DIR/token"
    _stub_op "partial-2014" 1
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    local stamp="$TEST_TEMP_DIR/token.backoff"
    assert_equals "1" "$(_op_calls)" "first failing refresh invokes op"
    assert_file_exists "$stamp" "failed read writes the back-off stamp next to the token"
    assert_equals "600" "$(command stat -c '%a' "$stamp")" "stamp is mode 600"
    assert_not_contains "$(command cat "$stamp")" "partial-2014" \
        "stamp holds no op output"
    assert_not_contains "$(command cat "$stamp")" "old-key-2014" \
        "stamp holds no token material"
    assert_equals "old-key-2014" "$(command cat "$TEST_TEMP_DIR/token")" \
        "failed refresh still keeps the existing token"

    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "0" "$REFRESH_RC" "backed-off refresh exits 0"
    assert_equals "1" "$(_op_calls)" "refresh inside the back-off window does not invoke op"

    command touch -d '-400 seconds' "$stamp"
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "2" "$(_op_calls)" "refresh after the back-off window invokes op again"
}

test_refresh_backoff_tunable() {
    printf 'old-key-2014' >"$TEST_TEMP_DIR/token"
    _stub_op "" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_file_exists "$TEST_TEMP_DIR/token.backoff" "empty op output also writes the stamp"
    command touch -d '-30 seconds' "$TEST_TEMP_DIR/token.backoff"
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_BACKOFF=10
    assert_equals "2" "$(_op_calls)" "a 30s-old stamp does not block with BACKOFF=10"
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_BACKOFF=0
    assert_equals "3" "$(_op_calls)" "BACKOFF=0 disables the back-off"
}

test_refresh_stamp_replaces_planted_symlink() {
    # A symlink pre-planted at the predictable stamp path must be replaced by
    # the rename, never written through (shared /dev/shm).
    printf 'old-key-2014' >"$TEST_TEMP_DIR/token"
    printf 'victim-content' >"$TEST_TEMP_DIR/victim"
    command chmod 644 "$TEST_TEMP_DIR/victim"
    ln -s "$TEST_TEMP_DIR/victim" "$TEST_TEMP_DIR/token.backoff"
    command touch -h -d '-400 seconds' "$TEST_TEMP_DIR/token.backoff"
    _stub_op "partial-2014" 1
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "victim-content" "$(command cat "$TEST_TEMP_DIR/victim")" \
        "stamp write does not follow a planted symlink"
    assert_equals "644" "$(command stat -c '%a' "$TEST_TEMP_DIR/victim")" \
        "symlink target's mode untouched"
    if [ -L "$TEST_TEMP_DIR/token.backoff" ]; then
        fail_test "stamp path is still the planted symlink"
    else
        pass_test "stamp path replaced by a regular file"
    fi
    assert_equals "" "$(command find "$TEST_TEMP_DIR" -maxdepth 1 -name '.anthropic-auth-stamp.*')" \
        "stamp temp file cleaned up"
}

test_refresh_no_backoff_without_token() {
    # No token to fall back on: a young stamp must not keep every start keyless.
    printf 'refresh failed\n' >"$TEST_TEMP_DIR/token.backoff"
    _stub_op "first-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "1" "$(_op_calls)" "missing token file ignores the back-off"
    assert_equals "first-key-2014" "$(command cat "$TEST_TEMP_DIR/token")" \
        "token created despite a young stamp"
}

test_refresh_no_skip_with_empty_token() {
    # A zero-byte token is no fallback, so neither skip may keep op from
    # running. Each skip is checked alone, with every other condition for it
    # met, so only the non-empty-token guard can force the refresh.
    # Fresh-skip: young marker, token not newer than it, but empty.
    _mark
    : >"$TEST_TEMP_DIR/token"
    command touch -d '-10 seconds' "$TEST_TEMP_DIR/token" "$TEST_TEMP_DIR/token.refreshed"
    _stub_op "first-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=60
    assert_equals "1" "$(_op_calls)" "empty token file defeats the fresh-skip"
    assert_equals "first-key-2014" "$(command cat "$TEST_TEMP_DIR/token")" \
        "empty token file replaced"
    # Back-off: young owned stamp, no marker, empty token.
    command rm -f "$TEST_TEMP_DIR/token.refreshed"
    : >"$TEST_TEMP_DIR/token"
    printf 'refresh failed\n' >"$TEST_TEMP_DIR/token.backoff"
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=60
    assert_equals "2" "$(_op_calls)" "empty token file defeats the back-off"
}

test_refresh_future_stamp_is_stale() {
    printf 'old-key-2014' >"$TEST_TEMP_DIR/token"
    printf 'refresh failed\n' >"$TEST_TEMP_DIR/token.backoff"
    command touch -d '+1 hour' "$TEST_TEMP_DIR/token.backoff"
    _stub_op "new-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "1" "$(_op_calls)" "a future-dated stamp does not hold the back-off"
}

test_refresh_ignores_symlinked_stamp() {
    # A fresh symlink at the stamp path (e.g. planted by another user) must not
    # suppress the refresh, even when its target is a young regular file.
    printf 'old-key-2014' >"$TEST_TEMP_DIR/token"
    printf 'x' >"$TEST_TEMP_DIR/decoy"
    ln -s "$TEST_TEMP_DIR/decoy" "$TEST_TEMP_DIR/token.backoff"
    _stub_op "new-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "1" "$(_op_calls)" "a symlinked stamp is ignored"
    assert_equals "new-key-2014" "$(command cat "$TEST_TEMP_DIR/token")" \
        "refresh proceeds past a symlinked stamp"
}

test_refresh_invalid_tunables_use_defaults() {
    _mark
    _stub_op "new-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=abc
    assert_equals "0" "$(_op_calls)" "non-numeric MIN_AGE falls back to the 60s default"
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_MIN_AGE=-5
    assert_equals "0" "$(_op_calls)" "negative MIN_AGE falls back to the 60s default"
    assert_equals "0" "$REFRESH_RC" "invalid tunables still exit 0"
    # Same fallback for BACKOFF: a young stamp still holds under the 300s default.
    _mark '-120 seconds'
    printf 'refresh failed\n' >"$TEST_TEMP_DIR/token.backoff"
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF" CLAUDE_AUTH_REFRESH_BACKOFF=abc
    assert_equals "0" "$(_op_calls)" "non-numeric BACKOFF falls back to the 300s default"
}

test_refresh_success_clears_stamp() {
    printf 'old-key-2014' >"$TEST_TEMP_DIR/token"
    printf 'refresh failed\n' >"$TEST_TEMP_DIR/token.backoff"
    command touch -d '-400 seconds' "$TEST_TEMP_DIR/token.backoff"
    _stub_op "new-key-2014" 0
    _run_refresh OP_ANTHROPIC_AUTH_TOKEN_REF="$TOKEN_REF"
    assert_equals "new-key-2014" "$(command cat "$TEST_TEMP_DIR/token")" \
        "refresh past the back-off window succeeds"
    assert_file_not_exists "$TEST_TEMP_DIR/token.backoff" "successful refresh clears the stamp"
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
# Wiring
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

test_setup_installs_refresh_helper() {
    assert_file_contains "$SETUP_SRC" "features/lib/claude/claude-auth-refresh" \
        "claude-code-setup.sh installs claude-auth-refresh from the staged lib"
    assert_file_contains "$SETUP_SRC" "/usr/local/bin/claude-auth-refresh" \
        "claude-auth-refresh lands on PATH"
    if [ -x "$REFRESH_BIN" ]; then
        pass_test "claude-auth-refresh is executable in the repo"
    else
        fail_test "claude-auth-refresh is not executable in the repo"
    fi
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

run_test test_refresh_replaces_rotated_token "refresh replaces the boot-time token with the rotated value"
run_test test_refresh_strips_trailing_newline "refresh strips the trailing newline from op output"
run_test test_refresh_creates_missing_token_file "refresh creates the token file when absent"
run_test test_refresh_keeps_token_when_op_fails "refresh keeps the existing token when op read fails"
run_test test_refresh_keeps_token_when_op_empty "refresh keeps the existing token on empty op output"
run_test test_refresh_noop_without_ref "refresh is a silent no-op without OP_ANTHROPIC_AUTH_TOKEN_REF"
run_test test_refresh_noop_without_op "refresh is a no-op without op"
run_test test_refresh_times_out_hung_op "refresh bounds a hung op read with the timeout"
run_test test_refresh_keeps_token_in_unwritable_dir "refresh keeps the token when its dir is unwritable"
run_test test_refresh_without_timeout_binary "refresh works via the no-timeout fallback"
run_test test_refresh_without_timeout_keeps_token_on_failure "no-timeout fallback keeps the token on op failure"
run_test test_refresh_silent_under_xtrace "refresh never echoes the value under bash -x"
run_test test_refresh_skips_fresh_token "refresh skips op within MIN_AGE of the last refresh"
run_test test_refresh_runs_when_token_old "refresh runs once the last refresh is older than MIN_AGE"
run_test test_refresh_runs_when_token_mtime_in_future "refresh treats a future marker mtime as stale"
run_test test_refresh_runs_when_token_rewritten_after_refresh "a token rewritten after the refresh is re-resolved"
run_test test_refresh_runs_without_marker "a token with no refresh marker is not fresh"
run_test test_refresh_ignores_symlinked_marker "a symlinked refresh marker is ignored and replaced"
run_test test_refresh_backs_off_after_failure "refresh backs off after a failed op read, then retries"
run_test test_refresh_backoff_tunable "CLAUDE_AUTH_REFRESH_BACKOFF tunes and disables the back-off"
run_test test_refresh_stamp_replaces_planted_symlink "back-off stamp replaces a planted symlink instead of following it"
run_test test_refresh_no_backoff_without_token "back-off is ignored when there is no token file"
run_test test_refresh_no_skip_with_empty_token "an empty token file defeats the fresh-skip and back-off"
run_test test_refresh_future_stamp_is_stale "a future-dated stamp does not hold the back-off"
run_test test_refresh_ignores_symlinked_stamp "a symlinked stamp is ignored"
run_test test_refresh_invalid_tunables_use_defaults "invalid MIN_AGE falls back to the default"
run_test test_refresh_success_clears_stamp "successful refresh clears the back-off stamp"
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
run_test test_setup_installs_refresh_helper "claude-code-setup.sh installs claude-auth-refresh"
run_test test_rule_template_content "dk leaked rule template content"
run_test test_rule_installed_under_drumknott "dk leaked rule installed under DRUMKNOTT_IN_CONTAINER=1"
run_test test_rule_installed_when_dk_on_path "dk leaked rule installed when dk is on PATH"
run_test test_rule_skipped_without_drumknott "dk leaked rule skipped without drumknott"
run_test test_rule_absent_only_and_refresh "dk leaked rule is absent-only; --refresh rewrites"
run_test test_rules_called_from_skills_install "install_buildbound_skills wires in the rules install"

generate_report
