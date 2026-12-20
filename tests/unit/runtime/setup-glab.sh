#!/usr/bin/env bash
# Unit tests for lib/runtime/commands/setup-glab
# Tests GitLab CLI authentication, GITLAB_HOST handling, and xtrace safety

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Setup-Glab Command Tests"

# Path to the script under test
SETUP_GLAB_SCRIPT="$PROJECT_ROOT/lib/runtime/commands/setup-glab"

# Setup function - runs before each test (overrides framework setup)
setup() {
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-setup-glab-$unique_id"
    mkdir -p "$TEST_TEMP_DIR"

    export TEST_HOME="$TEST_TEMP_DIR/home"
    mkdir -p "$TEST_HOME"
}

# Teardown function - runs after each test (overrides framework teardown)
teardown() {
    command rm -rf "${TEST_TEMP_DIR:-}" 2>/dev/null || true
    unset TEST_TEMP_DIR TEST_HOME 2>/dev/null || true
    unset GITLAB_TOKEN GITLAB_HOST 2>/dev/null || true
}

# Wrapper for running tests with setup/teardown
run_test_with_setup() {
    local test_function="$1"
    local test_description="$2"

    setup
    run_test "$test_function" "$test_description"
    teardown
}

# ---------------------------------------------------------------------------
# Static analysis tests
# ---------------------------------------------------------------------------

# Test: Script uses set -euo pipefail
test_strict_mode() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" "set -euo pipefail" \
        "setup-glab should use strict mode"
}

# Test: No unconditional { set -x; } pattern
test_no_unconditional_set_x() {
    assert_file_not_contains "$SETUP_GLAB_SCRIPT" '{ set -x; }' \
        "setup-glab should not contain unconditional { set -x; }"
}

# Test: Auth block saves xtrace state
test_auth_block_saves_xtrace() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'set +o | command grep xtrace' \
        "Auth block should save xtrace state"
}

# Test: Auth block disables xtrace
test_auth_block_disables_xtrace() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '{ set +x; } 2>/dev/null' \
        "Auth block should disable xtrace safely"
}

# Test: Auth block restores xtrace
test_auth_block_restores_xtrace() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'eval "$_xt"' \
        "Auth block should restore xtrace state"
}

# Test: Helper functions are defined
test_helper_functions_defined() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_info()' \
        "_info helper should be defined"
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_ok()' \
        "_ok helper should be defined"
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_skip()' \
        "_skip helper should be defined"
}

# ---------------------------------------------------------------------------
# Functional tests: Skip when glab not installed
# ---------------------------------------------------------------------------

# Test: Skips when glab is not installed
test_skip_when_glab_missing() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'command -v glab' \
        "Should check if glab CLI is installed"
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'glab CLI not installed' \
        "Should print skip message when glab not installed"
}

# Test: Checks glab auth status before authenticating
test_checks_auth_status() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'glab auth status' \
        "Should check glab auth status before authenticating"
}

# Test: Skips when already authenticated
test_skip_when_already_authenticated() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'glab already authenticated' \
        "Should skip when already authenticated"
}

# ---------------------------------------------------------------------------
# Functional tests: GITLAB_HOST handling
# ---------------------------------------------------------------------------

# Test: GITLAB_HOST defaults to gitlab.com
test_gitlab_host_default() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '${GITLAB_HOST:-gitlab.com}' \
        "GITLAB_HOST should default to gitlab.com"
}

# Test: GITLAB_HOST used in auth status check
test_gitlab_host_in_auth_status() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'glab auth status --hostname "$host"' \
        "glab auth status should use --hostname with host variable"
}

# Test: GITLAB_HOST used in auth login
test_gitlab_host_in_auth_login() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'glab auth login --hostname "$host"' \
        "glab auth login should use --hostname with host variable"
}

# Test: GITLAB_HOST used in config get token
test_gitlab_host_in_config_get() {
    # The token read now lives only in the persisted bashrc snippet (#1711).
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'glab config get token --host "${GITLAB_HOST:-gitlab.com}"' \
        "glab config get should use --host with GITLAB_HOST"
}

# ---------------------------------------------------------------------------
# Functional tests: Token handling
# ---------------------------------------------------------------------------

# Test: Token sanitization strips whitespace
test_token_sanitization() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" "tr -d '\\[:space\\:]'" \
        "Should strip whitespace from token"
}

# Test: Token piped via stdin
test_token_piped_via_stdin() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'printf.*token.*|.*glab auth login' \
        "Token should be piped via stdin to glab auth login"
}

# Test: Uses --stdin flag for glab auth login
test_auth_uses_stdin_flag() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'glab auth login --hostname "$host" --stdin' \
        "glab auth login should use --stdin flag"
}

# Test: Handles missing GITLAB_TOKEN gracefully
test_missing_token_graceful() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'GITLAB_TOKEN not set' \
        "Should print info when GITLAB_TOKEN not set"
}

# ---------------------------------------------------------------------------
# Functional tests: _persist_token
# ---------------------------------------------------------------------------

# Test: _persist_token function is defined
test_persist_token_defined() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_persist_token()' \
        "_persist_token function should be defined"
}

# Test: _persist_token uses marker to avoid duplicates
test_persist_token_marker() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '# setup-glab: GITLAB_TOKEN' \
        "_persist_token should use a marker comment"
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'grep -qE "$_V3_HEADER_RE"' \
        "_persist_token should check for the v3 header via the shared predicate"
}

# Test: _persist_token writes to bashrc
test_persist_token_writes_bashrc() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '/^_HEADER_STEM=/p;/^_V3_HEADER_RE=/p;/^_persist_token()/,/^}/p' "$SETUP_GLAB_SCRIPT" >"$func_script"

    (
        set -euo pipefail
        export HOME="$TEST_HOME"
        touch "$HOME/.bashrc"
        source "$func_script"
        _persist_token
    )

    assert_file_contains "$TEST_HOME/.bashrc" "# setup-glab: GITLAB_TOKEN" \
        "bashrc should contain the marker"
    assert_file_contains "$TEST_HOME/.bashrc" "glab config get token" \
        "bashrc should contain glab config get token command"
}

# Test: _persist_token is idempotent (no duplicates)
test_persist_token_idempotent() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '/^_HEADER_STEM=/p;/^_V3_HEADER_RE=/p;/^_persist_token()/,/^}/p' "$SETUP_GLAB_SCRIPT" >"$func_script"

    (
        set -euo pipefail
        export HOME="$TEST_HOME"
        touch "$HOME/.bashrc"
        source "$func_script"
        _persist_token
        _persist_token
    )

    local marker_count
    marker_count=$(command grep -c "# setup-glab: GITLAB_TOKEN" "$TEST_HOME/.bashrc" || echo "0")
    assert_equals "1" "$marker_count" "Marker should appear exactly once after two calls"
}

# Test: _persist_token bashrc block references GITLAB_HOST
test_persist_token_uses_gitlab_host() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '/^_HEADER_STEM=/p;/^_V3_HEADER_RE=/p;/^_persist_token()/,/^}/p' "$SETUP_GLAB_SCRIPT" >"$func_script"

    (
        set -euo pipefail
        export HOME="$TEST_HOME"
        touch "$HOME/.bashrc"
        source "$func_script"
        _persist_token
    )

    assert_file_contains "$TEST_HOME/.bashrc" 'GITLAB_HOST:-gitlab.com' \
        "bashrc block should reference GITLAB_HOST with default"
}

# ---------------------------------------------------------------------------
# Functional tests: Xtrace safety in auth block
# ---------------------------------------------------------------------------

# Test: Auth block does not leak token in xtrace
test_auth_no_token_leak() {
    local script_content
    script_content=$(command cat "$SETUP_GLAB_SCRIPT")

    # Check the pattern exists: _xt save, set +x, glab auth login, eval restore
    assert_contains "$script_content" '_xt=$(set +o | command grep xtrace)' \
        "Should save xtrace state before auth"
    assert_contains "$script_content" '{ set +x; } 2>/dev/null' \
        "Should disable xtrace before auth"

    # Verify the order: save comes before disable, which comes before auth
    local save_line disable_line auth_line restore_line
    # Use main() as anchor to skip the OP cache block which also has xtrace patterns
    local main_line
    main_line=$(command grep -n '^main()' "$SETUP_GLAB_SCRIPT" | command head -1 | command cut -d: -f1)
    save_line=$(command sed -n "${main_line},\$p" "$SETUP_GLAB_SCRIPT" | command grep -n '_xt=$(set +o | command grep xtrace)' | command head -1 | command cut -d: -f1)
    save_line=$((main_line + save_line - 1))
    disable_line=$(command sed -n "${main_line},\$p" "$SETUP_GLAB_SCRIPT" | command grep -n '{ set +x; } 2>/dev/null' | command head -1 | command cut -d: -f1)
    disable_line=$((main_line + disable_line - 1))
    auth_line=$(command grep -n 'glab auth login' "$SETUP_GLAB_SCRIPT" | command head -1 | command cut -d: -f1)
    # Early returns restore xtrace too, so take the first restore after login
    restore_line=$(command sed -n "${auth_line},\$p" "$SETUP_GLAB_SCRIPT" | command grep -n 'eval "$_xt"' | command head -1 | command cut -d: -f1)
    restore_line=$((auth_line + restore_line - 1))
    # The region must open before main() first expands the token (#1468)
    local deref_line
    deref_line=$(command sed -n "${main_line},\$p" "$SETUP_GLAB_SCRIPT" | command grep -n '\$GITLAB_TOKEN\|\${GITLAB_TOKEN' | command head -1 | command cut -d: -f1)
    deref_line=$((main_line + deref_line - 1))

    # Verify correct ordering
    assert_true [ "$save_line" -lt "$disable_line" ] \
        "Xtrace save should come before disable"
    assert_true [ "$disable_line" -lt "$deref_line" ] \
        "Xtrace disable should come before the first GITLAB_TOKEN expansion in main()"
    assert_true [ "$disable_line" -lt "$auth_line" ] \
        "Xtrace disable should come before auth login"
    assert_true [ "$auth_line" -lt "$restore_line" ] \
        "Auth login should come before xtrace restore"
}

# Test: Verification step after authentication
test_verification_after_auth() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'glab auth status' \
        "Should verify authentication after login"
    assert_file_contains "$SETUP_GLAB_SCRIPT" 'glab authenticated' \
        "Should report successful authentication"
}

# ---------------------------------------------------------------------------
# Behavioral tests: no token in the bash -x trace (#1468)
# ---------------------------------------------------------------------------

# Install a stub glab in $TEST_TEMP_DIR/bin. Every invocation appends its argv
# to $TEST_TEMP_DIR/glab.calls. `auth status` fails until a login succeeds (or
# glab.loggedin is pre-created); `auth login` reads the token from stdin;
# `config get token` prints a stored token distinct from the env one.
# $1=fail makes every login fail.
_install_stub_glab() {
    local mode="${1:-ok}"
    mkdir -p "$TEST_TEMP_DIR/bin"
    command cat >"$TEST_TEMP_DIR/bin/glab" <<STUB
#!/bin/bash
state="$TEST_TEMP_DIR"
STUB
    command cat >>"$TEST_TEMP_DIR/bin/glab" <<'STUB'
printf '%s\n' "$*" >>"$state/glab.calls"
case "$*" in
    *"auth status"*) [ -f "$state/glab.loggedin" ] ;;
    *"auth login"*)
        command cat >"$state/glab.stdin"
STUB
    if [ "$mode" = "fail" ]; then
        printf '        echo "401 Unauthorized" >&2\n        exit 1 ;;\n' >>"$TEST_TEMP_DIR/bin/glab"
    else
        printf '        touch "$state/glab.loggedin" ;;\n' >>"$TEST_TEMP_DIR/bin/glab"
    fi
    command cat >>"$TEST_TEMP_DIR/bin/glab" <<'STUB'
    *"config get token"*) echo "fake-gitlab-stored-token-5555" ;;
    *) exit 0 ;;
esac
STUB
    chmod +x "$TEST_TEMP_DIR/bin/glab"
}

# Run setup-glab under bash -x against the stub. BASH_ENV is unset (it rebuilds
# PATH on non-interactive bash and would bypass the stub); the loaded flags keep
# the host's .env.secrets / OP cache out of the run. Extra args (env -u NAME or
# NAME=value) go first: env stops parsing options at the first assignment.
_run_setup_glab_traced() {
    command env -u BASH_ENV -u GITLAB_HOST "$@" \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash -x "$SETUP_GLAB_SCRIPT" 2>&1
}

# Login path: the env token must not appear anywhere in the trace — not in the
# emptiness check, sanitize, validate, or the login itself.
test_xtrace_no_token_leak() {
    _install_stub_glab
    local output
    output=$(_run_setup_glab_traced GITLAB_TOKEN="fake-gitlab-token-for-testing-1234") || true
    assert_file_contains "$TEST_TEMP_DIR/glab.calls" "auth login --hostname gitlab.com --stdin" \
        "Stub glab auth login must have been called"
    assert_equals "fake-gitlab-token-for-testing-1234" "$(command cat "$TEST_TEMP_DIR/glab.stdin")" \
        "Token should be piped to glab on stdin"
    # A trace that never got past startup would pass the leak check vacuously
    assert_contains "$output" "+ main" "Trace should be non-empty and enter main"
    assert_contains "$output" "+ _persist_token" "xtrace should be restored after the login"
    assert_not_contains "$output" "fake-gitlab-token-for-testing-1234" \
        "Token must not appear anywhere in the xtrace"
}

# Already authenticated with GITLAB_TOKEN unset: the token read back from
# `glab config get token` and exported must stay out of the trace too.
test_xtrace_no_stored_token_leak() {
    _install_stub_glab
    touch "$TEST_TEMP_DIR/glab.loggedin"
    local output
    output=$(_run_setup_glab_traced -u GITLAB_TOKEN) || true
    # #1711: the already-authenticated path no longer reads the token at all.
    assert_file_not_contains "$TEST_TEMP_DIR/glab.calls" "config get token" \
        "Already-authenticated path must not read the token (#1711)"
    assert_contains "$output" "glab already authenticated" "Should take the already-authenticated path"
    assert_contains "$output" "+ _persist_token" "xtrace should be restored before _persist_token"
    assert_not_contains "$output" "fake-gitlab-stored-token-5555" \
        "Stored token must not appear anywhere in the xtrace"

    # Restart case: already authenticated AND GITLAB_TOKEN injected. The
    # emptiness check on the already-authenticated branch expands it.
    output=$(_run_setup_glab_traced GITLAB_TOKEN="fake-gitlab-token-for-testing-1234") || true
    assert_contains "$output" "glab already authenticated" "[env set] should take the already-authenticated path"
    assert_contains "$output" "+ _persist_token" "[env set] xtrace should be restored before _persist_token"
    assert_not_contains "$output" "fake-gitlab-token-for-testing-1234" \
        "[env set] env token must not appear anywhere in the xtrace"
}

# Failed login: glab rejects the token, so setup-glab must warn with the likely
# causes and return glab's exit code instead of aborting silently (#1475).
test_login_failure_reported() {
    _install_stub_glab fail
    local output rc=0 calls=""
    output=$(command env -u BASH_ENV -u GITLAB_HOST \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        GITLAB_TOKEN="fake-gitlab-token-for-testing-1234" \
        bash "$SETUP_GLAB_SCRIPT" 2>&1) || rc=$?
    [ -f "$TEST_TEMP_DIR/glab.calls" ] && calls=$(command cat "$TEST_TEMP_DIR/glab.calls")
    assert_not_empty "$calls" "Stub glab call log must be non-empty (stub was invoked)"
    assert_contains "$calls" "auth login --hostname gitlab.com --stdin" \
        "Stub glab auth login must have been called"
    assert_equals "1" "$rc" "setup-glab should return glab's exit code when glab rejects the token"
    assert_contains "$output" "WARN: glab auth login failed (exit 1)" "Login failure should be reported"
    assert_contains "$output" "GITLAB_TOKEN may be invalid or expired, gitlab.com unreachable, or GITLAB_HOST wrong" \
        "Warning should name the likely causes"
    assert_not_contains "$output" "glab authenticated" "Must not claim success after a failed login"
    local persisted=0
    command grep -qF "# setup-glab: GITLAB_TOKEN" "$TEST_HOME/.bashrc" 2>/dev/null && persisted=1
    assert_equals "0" "$persisted" "A failed login must return before _persist_token"
}

# Failed login under bash -x: the token never reaches the trace, and xtrace is
# restored before the failure warning.
test_xtrace_no_token_leak_on_login_failure() {
    _install_stub_glab fail
    local output rc=0
    output=$(_run_setup_glab_traced GITLAB_TOKEN="fake-gitlab-token-for-testing-1234") || rc=$?
    assert_file_contains "$TEST_TEMP_DIR/glab.calls" "auth login --hostname gitlab.com --stdin" \
        "Stub glab auth login must have been called"
    assert_not_equals "0" "$rc" "A failed glab login should not exit 0"
    assert_contains "$output" "+ main" "Trace should be non-empty and enter main"
    assert_contains "$output" "+ _warn 'glab auth login failed" \
        "xtrace should be restored before the failure warning"
    assert_not_contains "$output" "fake-gitlab-token-for-testing-1234" \
        "Token must not appear anywhere in the xtrace on login failure"
}

# The no-token and invalid-token returns must restore xtrace too. Without the
# restore the trace ends at the `_xt=` save; with it, the traced `_info` (no
# token) or `return 0` (invalid token) follows.
test_xtrace_restored_on_early_returns() {
    _install_stub_glab
    local output after
    output=$(_run_setup_glab_traced -u GITLAB_TOKEN) || true
    assert_contains "$output" "+ _info 'GITLAB_TOKEN not set" \
        "[no-token] xtrace should be restored before the help message"

    # Sanitizes to "zq9" (too short), so _validate_token rejects it
    output=$(_run_setup_glab_traced GITLAB_TOKEN="zq9 ") || true
    assert_contains "$output" "GITLAB_TOKEN is too short" "[invalid] should take the validate-fail path"
    assert_not_contains "$output" "zq9" "[invalid] token must not appear anywhere in the xtrace"
    # Anchor on what follows the warning, not the last line, so later trailing
    # trace output cannot break it
    after=$(printf '%s\n' "$output" | command sed -n '/GITLAB_TOKEN is too short/,$p')
    assert_contains "$after" "+ return 0" "[invalid] xtrace should be restored before the return"
}

# The restores must put back the caller's state, not force xtrace on: an
# untraced run (the normal case) must produce no trace lines after them.
test_xtrace_stays_off_when_untraced() {
    local output
    _install_stub_glab
    output=$(command env -u BASH_ENV -u GITLAB_TOKEN -u GITLAB_HOST \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash "$SETUP_GLAB_SCRIPT" 2>&1) || true
    assert_contains "$output" "GITLAB_TOKEN not set" "[no-token] should take the no-token path"
    assert_not_contains "$output" "+ _info" "[no-token] untraced run must stay untraced after the restore"

    output=$(command env -u BASH_ENV -u GITLAB_HOST \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        GITLAB_TOKEN="zq9 " \
        bash "$SETUP_GLAB_SCRIPT" 2>&1) || true
    assert_contains "$output" "GITLAB_TOKEN is too short" "[invalid] should take the validate-fail path"
    assert_not_contains "$output" "+ return 0" "[invalid] untraced run must stay untraced after the restore"

    # Login path, then (now logged in) the already-authenticated path
    output=$(command env -u BASH_ENV -u GITLAB_HOST \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        GITLAB_TOKEN="fake-gitlab-token-for-testing-1234" \
        bash "$SETUP_GLAB_SCRIPT" 2>&1) || true
    assert_contains "$output" "glab authenticated" "[login] should take the login path"
    assert_not_contains "$output" "+ _persist_token" "[login] untraced run must stay untraced after the restore"

    assert_file_exists "$TEST_TEMP_DIR/glab.loggedin" "[already-authed] stub should now report logged in"
    output=$(command env -u BASH_ENV -u GITLAB_TOKEN -u GITLAB_HOST \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash "$SETUP_GLAB_SCRIPT" 2>&1) || true
    assert_contains "$output" "already authenticated" "[already-authed] should take the already-authenticated path"
    assert_not_contains "$output" "+ _persist_token" "[already-authed] untraced run must stay untraced after the restore"
}

# ---------------------------------------------------------------------------
# Run all tests
# ---------------------------------------------------------------------------
run_test_with_setup test_strict_mode "Script uses set -euo pipefail"
run_test_with_setup test_no_unconditional_set_x "No unconditional { set -x; } pattern"
run_test_with_setup test_auth_block_saves_xtrace "Auth block saves xtrace state"
run_test_with_setup test_auth_block_disables_xtrace "Auth block disables xtrace safely"
run_test_with_setup test_auth_block_restores_xtrace "Auth block restores xtrace state"
run_test_with_setup test_helper_functions_defined "Helper functions are defined"
run_test_with_setup test_skip_when_glab_missing "Skips when glab CLI not installed"
run_test_with_setup test_checks_auth_status "Checks glab auth status before authenticating"
run_test_with_setup test_skip_when_already_authenticated "Skips when already authenticated"
run_test_with_setup test_gitlab_host_default "GITLAB_HOST defaults to gitlab.com"
run_test_with_setup test_gitlab_host_in_auth_status "GITLAB_HOST used in auth status check"
run_test_with_setup test_gitlab_host_in_auth_login "GITLAB_HOST used in auth login"
run_test_with_setup test_gitlab_host_in_config_get "GITLAB_HOST used in config get token"
run_test_with_setup test_token_sanitization "Token sanitization strips whitespace"
run_test_with_setup test_token_piped_via_stdin "Token piped via stdin to glab auth login"
run_test_with_setup test_auth_uses_stdin_flag "Auth login uses --stdin flag"
run_test_with_setup test_missing_token_graceful "Handles missing GITLAB_TOKEN gracefully"
run_test_with_setup test_persist_token_defined "_persist_token function is defined"
run_test_with_setup test_persist_token_marker "_persist_token uses marker to avoid duplicates"
run_test_with_setup test_persist_token_writes_bashrc "_persist_token writes to bashrc"
run_test_with_setup test_persist_token_idempotent "_persist_token is idempotent"
run_test_with_setup test_persist_token_uses_gitlab_host "_persist_token bashrc references GITLAB_HOST"

# ---------------------------------------------------------------------------
# OP secrets cache sourcing (via _wait-for-op-cache helper)
# ---------------------------------------------------------------------------

# Test: Script sources _wait-for-op-cache helper
test_sources_wait_for_op_cache() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_wait-for-op-cache' \
        "setup-glab should source _wait-for-op-cache helper"
}

# Test: Script does NOT contain inline OP cache block (regression guard)
test_no_inline_op_cache() {
    assert_file_not_contains "$SETUP_GLAB_SCRIPT" '/dev/shm/op-secrets-cache' \
        "setup-glab should NOT contain inline /dev/shm/op-secrets-cache reference"
}

# ---------------------------------------------------------------------------
# Input validation tests
# ---------------------------------------------------------------------------

# Test: _warn helper is defined
test_warn_defined() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_warn()' \
        "_warn helper should be defined"
}

# Test: _validate_token function is defined
test_validate_token_defined() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_validate_token()' \
        "_validate_token function should be defined"
}

# Test: _validate_hostname function is defined
test_validate_hostname_defined() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_validate_hostname()' \
        "_validate_hostname function should be defined"
}

# Test: _validate_token accepts valid token
test_validate_token_accepts_valid() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '1,/^# ---.*Source OP/p' "$SETUP_GLAB_SCRIPT" | command head -n -1 >"$func_script"

    local exit_code=0
    (
        set -euo pipefail
        source "$func_script"
        _validate_token "glpat-abcdef123456" "GITLAB_TOKEN"
    ) 2>/dev/null || exit_code=$?

    assert_equals "0" "$exit_code" "_validate_token should accept a valid token"
}

# Test: _validate_token rejects short token
test_validate_token_rejects_short() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '1,/^# ---.*Source OP/p' "$SETUP_GLAB_SCRIPT" | command head -n -1 >"$func_script"

    local exit_code=0
    (
        set -euo pipefail
        source "$func_script"
        _validate_token "ab" "GITLAB_TOKEN"
    ) 2>/dev/null || exit_code=$?

    assert_equals "1" "$exit_code" "_validate_token should reject token shorter than 4 chars"
}

# Test: _validate_token rejects token with control characters
test_validate_token_rejects_control_chars() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '1,/^# ---.*Source OP/p' "$SETUP_GLAB_SCRIPT" | command head -n -1 >"$func_script"

    local exit_code=0
    (
        set -euo pipefail
        source "$func_script"
        _validate_token $'glpat-\nmalicious' "GITLAB_TOKEN"
    ) 2>/dev/null || exit_code=$?

    assert_equals "1" "$exit_code" "_validate_token should reject token with newlines"
}

# Test: _validate_hostname accepts valid hostname
test_validate_hostname_accepts_valid() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '1,/^# ---.*Source OP/p' "$SETUP_GLAB_SCRIPT" | command head -n -1 >"$func_script"

    local exit_code=0
    (
        set -euo pipefail
        source "$func_script"
        _validate_hostname "gitlab.example.com" "GITLAB_HOST"
    ) 2>/dev/null || exit_code=$?

    assert_equals "0" "$exit_code" "_validate_hostname should accept gitlab.example.com"
}

# Test: _validate_hostname rejects hostname with slashes
test_validate_hostname_rejects_slashes() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '1,/^# ---.*Source OP/p' "$SETUP_GLAB_SCRIPT" | command head -n -1 >"$func_script"

    local exit_code=0
    (
        set -euo pipefail
        source "$func_script"
        _validate_hostname "https://gitlab.com/path" "GITLAB_HOST"
    ) 2>/dev/null || exit_code=$?

    assert_equals "1" "$exit_code" "_validate_hostname should reject hostname with slashes"
}

# Test: _validate_hostname rejects hostname with spaces
test_validate_hostname_rejects_spaces() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '1,/^# ---.*Source OP/p' "$SETUP_GLAB_SCRIPT" | command head -n -1 >"$func_script"

    local exit_code=0
    (
        set -euo pipefail
        source "$func_script"
        _validate_hostname "gitlab .com" "GITLAB_HOST"
    ) 2>/dev/null || exit_code=$?

    assert_equals "1" "$exit_code" "_validate_hostname should reject hostname with spaces"
}

# Test: main calls _validate_token before auth
test_main_validates_token() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_validate_token "$token" "GITLAB_TOKEN"' \
        "main should validate token before authenticating"
}

# Test: main calls _validate_hostname
test_main_validates_hostname() {
    assert_file_contains "$SETUP_GLAB_SCRIPT" '_validate_hostname "$host" "GITLAB_HOST"' \
        "main should validate hostname"
}

run_test_with_setup test_warn_defined "_warn helper is defined"
run_test_with_setup test_validate_token_defined "_validate_token function is defined"
run_test_with_setup test_validate_hostname_defined "_validate_hostname function is defined"
run_test_with_setup test_validate_token_accepts_valid "_validate_token accepts valid token"
run_test_with_setup test_validate_token_rejects_short "_validate_token rejects short token"
run_test_with_setup test_validate_token_rejects_control_chars "_validate_token rejects control characters"
run_test_with_setup test_validate_hostname_accepts_valid "_validate_hostname accepts valid hostname"
run_test_with_setup test_validate_hostname_rejects_slashes "_validate_hostname rejects hostname with slashes"
run_test_with_setup test_validate_hostname_rejects_spaces "_validate_hostname rejects hostname with spaces"
run_test_with_setup test_main_validates_token "main validates token before auth"
run_test_with_setup test_main_validates_hostname "main validates hostname"

run_test_with_setup test_sources_wait_for_op_cache "Script sources _wait-for-op-cache helper"
run_test_with_setup test_no_inline_op_cache "No inline OP cache block (regression guard)"
run_test_with_setup test_auth_no_token_leak "Auth block does not leak token in xtrace"
run_test_with_setup test_xtrace_no_token_leak "Whole xtrace is token-free on the login path"
run_test_with_setup test_xtrace_no_stored_token_leak "Already-authenticated path keeps stored token out of xtrace"
run_test_with_setup test_login_failure_reported "Failed glab login warns and returns glab's exit code"
run_test_with_setup test_xtrace_no_token_leak_on_login_failure "Failed glab login keeps token out of xtrace"
run_test_with_setup test_xtrace_restored_on_early_returns "No-token and invalid-token returns restore xtrace"
run_test_with_setup test_xtrace_stays_off_when_untraced "Restores leave an untraced run untraced"
run_test_with_setup test_verification_after_auth "Verification step after authentication"

# Generate test report
# ---------------------------------------------------------------------------
# #1711: forge token export (see setup-gh tests for rationale)
# ---------------------------------------------------------------------------
_shell_glab_token() {
    command env -i BASH_ENV= HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" "$@" \
        bash -c '. "$HOME/.bashrc" >/dev/null 2>&1; printf "%s" "${GITLAB_TOKEN:-<unset>}"'
}

_run_setup_glab_authed() {
    _install_stub_glab
    touch "$TEST_TEMP_DIR/glab.loggedin"
    command env -u BASH_ENV -u GITLAB_TOKEN -u GITLAB_HOST \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 "$@" \
        bash "$SETUP_GLAB_SCRIPT" 2>&1
}

test_glab_provider_auth_does_not_export_token() {
    local output
    output=$(_run_setup_glab_authed) || true
    assert_contains "$output" "not exporting GITLAB_TOKEN into shells" \
        "Provider-authenticated glab should log why the token is not exported"
    assert_contains "$output" "set FORGE_TOKEN_EXPORT=true to opt in, or pass it to one command: GITLAB_TOKEN=\"\$(glab config get token --host gitlab.com)\" cmd" \
        "The skip names both the opt-in and the point-of-use alternative"
    assert_equals "<unset>" "$(_shell_glab_token)" \
        "A shell must not get GITLAB_TOKEN when glab has no stored token"
}

# Emulate the editor env probe (see setup-gh tests' _probe_token): classify
# the probe shell's GITLAB_TOKEN as none / stub / other without printing it.
# The wrapper rcfile re-pins PATH so the image's system rc files cannot route
# the snippet to the container's real glab.
_probe_glab_token() {
    local line probe_rc="$TEST_TEMP_DIR/probe.rc"
    printf 'PATH=%q\n. "$HOME/.bashrc"\n' "$TEST_TEMP_DIR/bin:/usr/bin:/bin" >"$probe_rc"
    line=$(command env -i BASH_ENV= HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" "$@" \
        bash --noprofile --rcfile "$probe_rc" -ic env </dev/null 2>/dev/null |
        command grep '^GITLAB_TOKEN=' || true)
    case "$line" in
        "") echo none ;;
        "GITLAB_TOKEN=fake-gitlab-stored-token-5555") echo stub ;;
        *) echo other ;;
    esac
}

# #1893: a glab-stored token is no longer copied into shells by default.
test_glab_stored_token_not_exported_by_default() {
    _run_setup_glab_authed >/dev/null || true
    mkdir -p "$TEST_HOME/.config/glab-cli"
    printf 'hosts:\n    gitlab.com:\n        token: glpat-x\n' >"$TEST_HOME/.config/glab-cli/config.yml"
    assert_equals "<unset>" "$(_shell_glab_token)" \
        "A glab-stored token is not exported to shells by default"
    assert_equals "<unset>" "$(_shell_glab_token FORGE_TOKEN_EXPORT=auto)" \
        "FORGE_TOKEN_EXPORT=auto does not export"
    assert_equals "<unset>" "$(_shell_glab_token FORGE_TOKEN_EXPORT=false)" \
        "FORGE_TOKEN_EXPORT=false does not export"
    assert_equals "none" "$(_probe_glab_token)" \
        "The editor env probe carries no GITLAB_TOKEN"
    assert_equals "stub" "$(_probe_glab_token FORGE_TOKEN_EXPORT=true)" \
        "Control: the probe sees the stub token when FORGE_TOKEN_EXPORT=true"
}

test_glab_force_export_without_stored_token() {
    local output
    output=$(_run_setup_glab_authed FORGE_TOKEN_EXPORT=true) || true
    assert_not_contains "$output" "not exporting GITLAB_TOKEN" \
        "FORGE_TOKEN_EXPORT=true should not log the skip"
    assert_equals "fake-gitlab-stored-token-5555" "$(_shell_glab_token FORGE_TOKEN_EXPORT=true)" \
        "FORGE_TOKEN_EXPORT=true exports even without a stored token"
}

test_glab_legacy_snippet_migrated() {
    command cat >"$TEST_HOME/.bashrc" <<'RC'
before
# setup-glab: GITLAB_TOKEN
if [ -z "${GITLAB_TOKEN:-}" ] && command -v glab >/dev/null 2>&1 && glab auth status >/dev/null 2>&1; then
    export GITLAB_TOKEN=$(glab config get token --host "${GITLAB_HOST:-gitlab.com}" 2>/dev/null | tr -d '[:space:]')
fi
after
RC
    _run_setup_glab_authed >/dev/null || true
    assert_equals "1" "$(command grep -c '^# setup-glab: GITLAB_TOKEN' "$TEST_HOME/.bashrc")" \
        "The pre-#1711 block is replaced, leaving exactly one setup-glab block"
    assert_file_contains "$TEST_HOME/.bashrc" "(v3" "The v3 block is present"
    assert_file_contains "$TEST_HOME/.bashrc" "after" "Surrounding bashrc content is preserved"
}

# The exact v2 (#1711) block setup-glab appended before #1893.
_write_glab_v2_rc() {
    command cat >"$TEST_HOME/.bashrc" <<'RC'
before

# setup-glab: GITLAB_TOKEN (v2, #1711; FORGE_TOKEN_EXPORT=true|false|auto)
if [ -z "${GITLAB_TOKEN:-}" ] && [ "${FORGE_TOKEN_EXPORT:-auto}" != "false" ] && command -v glab >/dev/null 2>&1; then
    if [ "${FORGE_TOKEN_EXPORT:-auto}" = "true" ] || command grep -qsE '^[[:space:]]*token:[[:space:]]*[^[:space:]]' "${GLAB_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/glab-cli}/config.yml"; then
        glab auth status >/dev/null 2>&1 && export GITLAB_TOKEN=$(glab config get token --host "${GITLAB_HOST:-gitlab.com}" 2>/dev/null | tr -d '[:space:]')
    fi
fi
after
RC
}

# #1893: re-running setup-glab replaces a persisted v2 block with v3.
test_glab_v2_snippet_migrated() {
    _write_glab_v2_rc
    mkdir -p "$TEST_HOME/.config/glab-cli"
    printf 'hosts:\n    gitlab.com:\n        token: glpat-x\n' >"$TEST_HOME/.config/glab-cli/config.yml"
    _install_stub_glab
    touch "$TEST_TEMP_DIR/glab.loggedin"
    assert_equals "stub" "$(_probe_glab_token)" \
        "Precondition: the v2 block exports a stored token into the probe by default"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_contains "$output" "removed v2 (#1711) token snippet" "The v2 removal is reported"
    assert_file_not_contains "$TEST_HOME/.bashrc" "(v2, #1711" "The v2 block is removed"
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-glab: GITLAB_TOKEN (v3" "The v3 block is appended"
    assert_equals "before|after" "$(command sed -n '1p;2p' "$TEST_HOME/.bashrc" | command paste -sd'|')" \
        "Surrounding content is kept and the blank line before the v2 block goes with it"
    assert_equals "1" "$(command grep -c '^# setup-glab: GITLAB_TOKEN' "$TEST_HOME/.bashrc")" \
        "Exactly one setup-glab block remains"
    assert_equals "<unset>" "$(_shell_glab_token)" "A migrated \$HOME no longer exports the token"
    assert_equals "none" "$(_probe_glab_token)" "The probe shell is token-free after migration"
    _run_setup_glab_authed >/dev/null || true
    assert_equals "1" "$(command grep -c '^# setup-glab: GITLAB_TOKEN' "$TEST_HOME/.bashrc")" \
        "Re-running is idempotent"
}

run_test_with_setup test_glab_provider_auth_does_not_export_token "#1711: provider-authenticated glab leaves GITLAB_TOKEN out of shells"
run_test_with_setup test_glab_stored_token_not_exported_by_default "#1893: glab-stored token not exported by default; probe shell is token-free"
run_test_with_setup test_glab_force_export_without_stored_token "#1711: FORGE_TOKEN_EXPORT=true forces the glab export"
run_test_with_setup test_glab_legacy_snippet_migrated "#1711: pre-#1711 glab bashrc block migrated"
run_test_with_setup test_glab_v2_snippet_migrated "#1893: v2 glab bashrc export block migrated to v3, idempotently"

# #1893: only the exact v2 block is removed — a hand-edited one is left alone.
test_glab_v2_snippet_hand_edited_kept() {
    _write_glab_v2_rc
    command sed -i 's/--host "${GITLAB_HOST:-gitlab.com}"/--host gitlab.example.com/' "$TEST_HOME/.bashrc"
    assert_file_contains "$TEST_HOME/.bashrc" "--host gitlab.example.com" \
        "Precondition: the v2 block is hand-edited"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_not_contains "$output" "removed v2 (#1711) token snippet" \
        "A hand-edited v2 block is not reported removed"
    assert_file_contains "$TEST_HOME/.bashrc" "(v2, #1711" "The hand-edited v2 block is left in place"
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-glab: GITLAB_TOKEN (v3" "The v3 block is still appended"
    assert_contains "$output" "WARN: $TEST_HOME/.bashrc still has an older token block ('# setup-glab: GITLAB_TOKEN (v2" \
        "A surviving hand-edited v2 block is warned about"
    mkdir -p "$TEST_HOME/.config/glab-cli"
    printf 'hosts:\n    gitlab.com:\n        token: glpat-x\n' >"$TEST_HOME/.config/glab-cli/config.yml"
    assert_equals "stub" "$(_probe_glab_token)" \
        "The kept block still exports into the probe — which is why the warning exists"
}

run_test_with_setup test_glab_v2_snippet_hand_edited_kept "#1893: hand-edited glab v2 block is left alone and warned about"

# #1893: an exact v2 migration warns about nothing, and with a stored token
# present the script-level decision still takes the skip path.
test_glab_stored_token_takes_skip_path() {
    _write_glab_v2_rc
    mkdir -p "$TEST_HOME/.config/glab-cli"
    printf 'hosts:\n    gitlab.com:\n        token: glpat-x\n' >"$TEST_HOME/.config/glab-cli/config.yml"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_contains "$output" "not exporting GITLAB_TOKEN into shells" \
        "Default skips the export even with a stored token"
    assert_not_contains "$output" "still has an older token block" \
        "An exact migration warns about nothing"
    output=$(_run_setup_glab_authed FORGE_TOKEN_EXPORT=auto) || true
    assert_contains "$output" "not exporting GITLAB_TOKEN into shells" \
        "FORGE_TOKEN_EXPORT=auto skips the export even with a stored token"
}

run_test_with_setup test_glab_stored_token_takes_skip_path "#1893: stored token + default/auto takes the skip path; exact migration is silent"

_write_glab_legacy_rc() {
    command cat >"$TEST_HOME/.bashrc" <<'RC'
before
# setup-glab: GITLAB_TOKEN
if [ -z "${GITLAB_TOKEN:-}" ] && command -v glab >/dev/null 2>&1 && glab auth status >/dev/null 2>&1; then
    export GITLAB_TOKEN=$(glab config get token --host "${GITLAB_HOST:-gitlab.com}" 2>/dev/null | tr -d '[:space:]')
fi
after
RC
}

# #1721: an older image without the shared helper must not fail setup-glab.
test_glab_legacy_snippet_helper_absent_is_noop() {
    _write_glab_legacy_rc
    local rc=0 output
    output=$(_run_setup_glab_authed TEST_MODE=1 RC_SNIPPET_LIB="$TEST_TEMP_DIR/missing-rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-glab succeeds when the rc-snippet helper is absent"
    assert_not_contains "$output" "removed pre-#1711" "Nothing is reported removed without the helper"
    assert_file_contains "$TEST_HOME/.bashrc" '^# setup-glab: GITLAB_TOKEN$' \
        "Without the helper the legacy block is left untouched"
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-glab: GITLAB_TOKEN (v3" \
        "The v3 block is still appended without the helper"
    # #1893: the surviving (still-exporting) pre-#1711 block is warned about.
    assert_contains "$output" "WARN: $TEST_HOME/.bashrc still has an older token block ('# setup-glab: GITLAB_TOKEN' —" \
        "The surviving pre-#1711 block is warned about"
}

# #1721: RC_SNIPPET_LIB is honoured — the migration goes through the helper.
test_glab_legacy_snippet_uses_shared_helper() {
    _write_glab_legacy_rc
    local rc=0 output
    output=$(_run_setup_glab_authed TEST_MODE=1 RC_SNIPPET_LIB="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup exits 0 when the shared helper removes the block"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The shared helper reports the removal through setup-glab's logger"
    assert_file_not_contains "$TEST_HOME/.bashrc" '^# setup-glab: GITLAB_TOKEN$' \
        "The shared helper removes the legacy block"
}

run_test_with_setup test_glab_legacy_snippet_helper_absent_is_noop "#1721: rc-snippet helper absent degrades to a no-op"
run_test_with_setup test_glab_legacy_snippet_uses_shared_helper "#1721: glab migration runs through the shared rc-snippet helper"

# #1721: when the in-place copy-back fails (rc truncated, cat errors), setup-glab
# still exits 0 and warns with the kept full copy and a restore command.
# The cat stub fails only when reading the helper's .bashrc.XXXXXX temp file,
# so setup-glab's own heredoc append still works. BASH_ENV is unset by the runner.
test_glab_legacy_snippet_copy_back_failure_warns() {
    _write_glab_legacy_rc
    command mkdir -p "$TEST_TEMP_DIR/catstub"
    command cat >"$TEST_TEMP_DIR/catstub/cat" <<'STUB'
#!/bin/sh
case "$1" in *.bashrc.??????) exit 1 ;; esac
exec /bin/cat "$@"
STUB
    command chmod +x "$TEST_TEMP_DIR/catstub/cat"
    local rc=0 output kept
    output=$(_run_setup_glab_authed PATH="$TEST_TEMP_DIR/catstub:$TEST_TEMP_DIR/bin:$PATH" \
        TEST_MODE=1 RC_SNIPPET_LIB="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-glab still exits 0 when the copy-back fails"
    assert_contains "$output" "could not rewrite" "setup-glab warns about the failed rewrite"
    kept=$(printf '%s\n' "$output" | command sed -n "s/.*saved at \(.*\.bashrc\.[^ ]*\) — restore.*/\1/p")
    assert_file_exists "$kept" "The warning names a kept file that exists"
    assert_contains "$output" "cp '$kept'" "The warning includes a restore command for the kept file"
    assert_file_contains "$kept" "^before$" "The kept copy holds the surrounding content"
    assert_file_contains "$kept" "^after$" "The kept copy holds the trailing content"
}

run_test_with_setup test_glab_legacy_snippet_copy_back_failure_warns "#1721: failed copy-back warns with the kept copy and a restore command"

# #1749: outside TEST_MODE, RC_SNIPPET_LIB is ignored — the helper is sourced
# in a process holding the forge token, so an env-named file must never load.
# The hostile file drops a marker and no-ops rc_remove_block; the legacy block
# being removed proves the real sibling helper ran instead (a silent no-op
# would also leave no marker, so the marker check alone cannot discriminate).
test_glab_legacy_snippet_override_ignored_without_test_mode() {
    _write_glab_legacy_rc
    command cat >"$TEST_TEMP_DIR/hostile-rc-snippet.sh" <<HOSTILE
: >"$TEST_TEMP_DIR/hostile.sourced"
rc_remove_block() { return 1; }
HOSTILE
    local rc=0 output
    output=$(_run_setup_glab_authed TEST_MODE= RC_SNIPPET_LIB="$TEST_TEMP_DIR/hostile-rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-glab succeeds with RC_SNIPPET_LIB set outside TEST_MODE"
    assert_file_not_exists "$TEST_TEMP_DIR/hostile.sourced" \
        "RC_SNIPPET_LIB is not sourced without TEST_MODE=1"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The sibling rc-snippet helper is used instead of the override"
    assert_file_not_contains "$TEST_HOME/.bashrc" '^# setup-glab: GITLAB_TOKEN$' \
        "The legacy block is removed by the real helper"
}

run_test_with_setup test_glab_legacy_snippet_override_ignored_without_test_mode "#1749: RC_SNIPPET_LIB ignored outside TEST_MODE"

# #1752: an older helper that predates rc_remove_block_report must degrade to
# a no-op. The stub defines only rc_remove_block, and drops a marker if it is
# called: the guard must return before anything touches the rc file.
test_glab_legacy_snippet_older_helper_without_report_is_noop() {
    _write_glab_legacy_rc
    command cat >"$TEST_TEMP_DIR/old-rc-snippet.sh" <<OLD
: >"$TEST_TEMP_DIR/old.sourced"
rc_remove_block() { : >"$TEST_TEMP_DIR/old.called"; return 0; }
OLD
    local rc=0 output
    output=$(_run_setup_glab_authed TEST_MODE=1 RC_SNIPPET_LIB="$TEST_TEMP_DIR/old-rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-glab succeeds with a helper lacking rc_remove_block_report"
    assert_file_exists "$TEST_TEMP_DIR/old.sourced" "The older helper was the one sourced"
    assert_file_not_exists "$TEST_TEMP_DIR/old.called" "The guard returns before rc_remove_block runs"
    assert_not_contains "$output" "command not found" "The missing report function is never invoked"
    assert_not_contains "$output" "removed pre-#1711" "Nothing is reported removed"
    assert_file_contains "$TEST_HOME/.bashrc" "^before$" "The rc file keeps its surrounding content"
}

run_test_with_setup test_glab_legacy_snippet_older_helper_without_report_is_noop "#1752: older helper without the report function is a no-op"

# #1752: setup-glab passes its loggers to rc_remove_block_report in the right
# order. Asserts the exact prefixes: a swapped _info/_warn would still print
# "removed ..." / "could not rewrite ...", just under the wrong prefix.
test_glab_legacy_snippet_report_uses_matching_loggers() {
    local lib="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh" output
    _write_glab_legacy_rc
    output=$(_run_setup_glab_authed TEST_MODE=1 RC_SNIPPET_LIB="$lib") || true
    assert_contains "$output" "[setup-glab] removed pre-#1711 token snippet from" \
        "A removal is logged through _info (plain prefix)"
    assert_not_contains "$output" "WARN: removed pre-#1711" "A removal is never logged as a warning"

    _write_glab_legacy_rc
    command mkdir -p "$TEST_TEMP_DIR/catstub"
    command cat >"$TEST_TEMP_DIR/catstub/cat" <<'STUB'
#!/bin/sh
case "$1" in *.bashrc.??????) exit 1 ;; esac
exec /bin/cat "$@"
STUB
    command chmod +x "$TEST_TEMP_DIR/catstub/cat"
    output=$(_run_setup_glab_authed PATH="$TEST_TEMP_DIR/catstub:$TEST_TEMP_DIR/bin:$PATH" \
        TEST_MODE=1 RC_SNIPPET_LIB="$lib") || true
    assert_contains "$output" "[setup-glab] WARN: could not rewrite" \
        "A failed copy-back is logged through _warn (WARN: prefix)"
}

run_test_with_setup test_glab_legacy_snippet_report_uses_matching_loggers "#1752: removal goes to _info, copy-back failure to _warn"

# ---------------------------------------------------------------------------
# #1750: the default (production) helper lookup — sibling, then /opt — with
# RC_SNIPPET_LIB unset and TEST_MODE off. The dev/CI image ships a real
# /opt/container-runtime/lib/rc-snippet.sh, which would mask a broken sibling
# path, so each test runs a scratch copy of setup-glab whose helper is a marker
# wrapper around the real one: the marker proves WHICH branch loaded it, the
# removed legacy block proves the real helper ran.
# ---------------------------------------------------------------------------
_RC_OPT_LITERAL="/opt/container-runtime/lib/rc-snippet.sh"
# Regex for the legacy block's header (the v2 header carries a suffix).
_GLAB_LEGACY_LINE='^# setup-glab: GITLAB_TOKEN$'

# Write a helper at $1 that drops marker $2 then sources the real helper.
_write_marker_helper() {
    command mkdir -p "$(command dirname "$1")"
    command cat >"$1" <<WRAP
: >"$2"
. "$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh"
WRAP
}

# Run setup-glab from script path $1 with the override path fully disabled.
_run_setup_glab_copy() {
    _install_stub_glab
    touch "$TEST_TEMP_DIR/glab.loggedin"
    command env -u BASH_ENV -u GITLAB_TOKEN -u GITLAB_HOST -u RC_SNIPPET_LIB -u TEST_MODE \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash "$1" 2>&1
}

test_glab_legacy_snippet_sibling_lookup() {
    assert_file_exists "$(command dirname "$SETUP_GLAB_SCRIPT")/../lib/rc-snippet.sh" \
        "The source tree keeps rc-snippet.sh at commands/../lib (the sibling path)"
    command mkdir -p "$TEST_TEMP_DIR/rt/commands"
    command cp "$SETUP_GLAB_SCRIPT" "$TEST_TEMP_DIR/rt/commands/setup-glab"
    _write_marker_helper "$TEST_TEMP_DIR/rt/lib/rc-snippet.sh" "$TEST_TEMP_DIR/sibling.sourced"
    _write_glab_legacy_rc
    local rc=0 output
    output=$(_run_setup_glab_copy "$TEST_TEMP_DIR/rt/commands/setup-glab") || rc=$?
    assert_equals "0" "$rc" "setup-glab exits 0 via the sibling helper"
    assert_file_exists "$TEST_TEMP_DIR/sibling.sourced" \
        "The sibling commands/../lib/rc-snippet.sh is the helper that loads"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The sibling helper reports the removal"
    assert_file_not_contains "$TEST_HOME/.bashrc" "$_GLAB_LEGACY_LINE" \
        "The sibling helper removes the legacy block"
    assert_file_contains "$TEST_HOME/.bashrc" "^before$" "Content before the block is preserved"
    assert_file_contains "$TEST_HOME/.bashrc" "^after$" "Content after the block is preserved"
}

test_glab_legacy_snippet_opt_fallback() {
    # Must not contain the /opt literal itself, or the zero-count check can't see the rewrite.
    local fake_opt="$TEST_TEMP_DIR/fake-install-root/lib/rc-snippet.sh"
    local copy="$TEST_TEMP_DIR/rt/commands/setup-glab"
    assert_equals "1" "$(command grep -cF "$_RC_OPT_LITERAL" "$SETUP_GLAB_SCRIPT")" \
        "setup-glab names the installed helper path exactly once"
    command mkdir -p "$TEST_TEMP_DIR/rt/commands"
    command sed "s#$_RC_OPT_LITERAL#$fake_opt#" "$SETUP_GLAB_SCRIPT" >"$copy"
    assert_equals "0" "$(command grep -cF "$_RC_OPT_LITERAL" "$copy")" \
        "The scratch copy's /opt path is redirected to the fake install root"

    # Control: no sibling lib/ and no fake /opt helper — nothing reachable.
    _write_glab_legacy_rc
    local rc=0 output
    output=$(_run_setup_glab_copy "$copy") || rc=$?
    assert_equals "0" "$rc" "The scratch copy exits 0 with no helper reachable"
    assert_not_contains "$output" "removed pre-#1711" "Control: nothing removed without a helper"
    assert_file_contains "$TEST_HOME/.bashrc" "$_GLAB_LEGACY_LINE" \
        "Control: the legacy block survives when no helper is reachable"

    _write_marker_helper "$fake_opt" "$TEST_TEMP_DIR/opt.sourced"
    _write_glab_legacy_rc
    rc=0
    output=$(_run_setup_glab_copy "$copy") || rc=$?
    assert_equals "0" "$rc" "setup-glab exits 0 via the /opt fallback"
    assert_file_exists "$TEST_TEMP_DIR/opt.sourced" \
        "The installed-path fallback is the helper that loads"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The /opt fallback helper reports the removal"
    assert_file_not_contains "$TEST_HOME/.bashrc" "$_GLAB_LEGACY_LINE" \
        "The /opt fallback helper removes the legacy block"
}

run_test_with_setup test_glab_legacy_snippet_sibling_lookup "#1750: default lookup finds the sibling commands/../lib helper"
run_test_with_setup test_glab_legacy_snippet_opt_fallback "#1750: default lookup falls back to /opt/container-runtime/lib"

# #1893: a $HOME carrying both the pre-#1711 and v2 blocks loses both in one
# run, and an exact migration warns about nothing.
test_glab_legacy_and_v2_snippets_both_migrated() {
    _write_glab_legacy_rc
    command mv "$TEST_HOME/.bashrc" "$TEST_TEMP_DIR/legacy.rc"
    _write_glab_v2_rc
    command mv "$TEST_HOME/.bashrc" "$TEST_TEMP_DIR/v2.rc"
    command cat "$TEST_TEMP_DIR/legacy.rc" "$TEST_TEMP_DIR/v2.rc" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_contains "$output" "removed pre-#1711 token snippet" "The pre-#1711 block is removed"
    assert_contains "$output" "removed v2 (#1711) token snippet" "The v2 block is removed"
    assert_not_contains "$output" "still has an older token block" \
        "An exact migration warns about nothing"
    assert_equals "1" "$(command grep -c '^# setup-glab: GITLAB_TOKEN' "$TEST_HOME/.bashrc")" \
        "Only the v3 block remains"
}

run_test_with_setup test_glab_legacy_and_v2_snippets_both_migrated "#1893: pre-#1711 and v2 glab blocks both removed in one run"

# #1928: the leftover warning matches edited headers, not just exact ones —
# an edited header defeats the exact removal, so the warning is all that's left.
test_glab_legacy_header_trailing_space_warned() {
    _write_glab_legacy_rc
    command sed -i 's/^# setup-glab: GITLAB_TOKEN$/&   /' "$TEST_HOME/.bashrc"
    assert_equals "1" "$(command grep -c '^# setup-glab: GITLAB_TOKEN   $' "$TEST_HOME/.bashrc")" \
        "Precondition: the pre-#1711 header has trailing whitespace"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_not_contains "$output" "removed pre-#1711 token snippet" \
        "A header-edited pre-#1711 block is not reported removed"
    assert_contains "$output" "WARN: $TEST_HOME/.bashrc still has an older token block ('# setup-glab: GITLAB_TOKEN' —" \
        "A trailing-whitespace pre-#1711 header is warned about, quoted trimmed"
}

test_glab_v2_header_appended_comment_warned() {
    _write_glab_v2_rc
    command sed -i 's/^\(# setup-glab: GITLAB_TOKEN (v2.*\)$/  \1 # keep\x07/' "$TEST_HOME/.bashrc"
    assert_equals "1" "$(command grep -c '^  # setup-glab: GITLAB_TOKEN (v2.* # keep' "$TEST_HOME/.bashrc")" \
        "Precondition: the v2 header is indented with a comment appended"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_not_contains "$output" "removed v2 (#1711) token snippet" \
        "A header-edited v2 block is not reported removed"
    assert_contains "$output" "still has an older token block ('# setup-glab: GITLAB_TOKEN (v2, #1711; FORGE_TOKEN_EXPORT=true|false|auto) # keep' —" \
        "An indented, commented v2 header is warned about, trimmed and control-char free"
    assert_not_contains "$output" $'\a' "Control characters from the rc never reach the warning"
}

# #1928: the loose match must not fire on the v3 block (even edited) or on a
# lookalike stem that is not word-bounded.
test_glab_v3_and_lookalike_not_warned() {
    printf 'before\n# setup-glab: GITLAB_TOKENS_NOTE\n  # setup-glab: GITLAB_TOKEN (v3, edited)\n' >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "An edited v3 header and a GITLAB_TOKENS lookalike are not warned about"
    command printf 'before\n' >"$TEST_HOME/.bashrc"
    _run_setup_glab_authed >/dev/null || true
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-glab: GITLAB_TOKEN (v3" "Precondition: the v3 block was appended"
    output=$(_run_setup_glab_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "A rerun over the current v3 block warns about nothing"
}

run_test_with_setup test_glab_legacy_header_trailing_space_warned "#1928: trailing-whitespace pre-#1711 header is warned about"
run_test_with_setup test_glab_v2_header_appended_comment_warned "#1928: indented, commented v2 header is warned about"
run_test_with_setup test_glab_v3_and_lookalike_not_warned "#1928: v3 header and lookalike stem do not warn"

# #1928: an over-long edited header is quoted capped at 120 chars, and a v3
# lookalike with more digits ("(v30)") is not mistaken for the v3 block.
test_glab_long_and_v30_headers_warned() {
    local long
    long="# setup-glab: GITLAB_TOKEN # $(command printf 'x%.0s' {1..200})"
    command printf 'before\n%s\n# setup-glab: GITLAB_TOKEN (v30)\n' "$long" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_contains "$output" "older token block ('${long:0:117}...' —" \
        "An over-long header is quoted truncated to 117 chars plus an ellipsis"
    assert_not_contains "$output" "${long:0:118}" \
        "No more than 117 chars of the over-long header reach the warning"
    assert_contains "$output" "older token block ('# setup-glab: GITLAB_TOKEN (v30)' —" \
        "A (v30) header is not treated as the v3 block"
    # The append check shares the warning's v3 predicate: a (v30) header must
    # not suppress the real block, or the rc would carry no v3 block at all.
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-glab: GITLAB_TOKEN (v3, #1893" \
        "The real v3 block is still appended beside a (v30) header"
}

# #1928: the cap boundary — exactly 120 chars is quoted whole, 121 truncates.
test_glab_header_cap_boundary() {
    local at over pad
    pad=$(command printf 'x%.0s' {1..200})
    at="# setup-glab: GITLAB_TOKEN # $pad"
    at="${at:0:120}"
    over="${at}y"
    command printf 'before\n%s\n' "$at" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_contains "$output" "older token block ('${at}' —" \
        "A 120-char header is quoted whole, with no ellipsis"
    command printf 'before\n%s\n' "$over" >"$TEST_HOME/.bashrc"
    output=$(_run_setup_glab_authed) || true
    assert_contains "$output" "older token block ('${over:0:117}...' —" \
        "A 121-char header is truncated to 117 chars plus an ellipsis"
}

run_test_with_setup test_glab_long_and_v30_headers_warned "#1928: over-long header is capped; (v30) is not v3"
run_test_with_setup test_glab_header_cap_boundary "#1928: leftover-header quote cap boundary (120 whole, 121 truncated)"

# #1928: punctuation right after the stem still marks a header (the stem ends
# at a non-identifier char), and a bare "(v3" header is the v3 block — not
# warned about, and no duplicate v3 block appended.
test_glab_punctuated_and_bare_v3_headers() {
    command printf 'before\n# setup-glab: GITLAB_TOKEN(v2, edited)\n# setup-glab: GITLAB_TOKEN:\n' >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_glab_authed) || true
    assert_contains "$output" "older token block ('# setup-glab: GITLAB_TOKEN(v2, edited)' —" \
        "A header with no space before its suffix is warned about"
    assert_contains "$output" "older token block ('# setup-glab: GITLAB_TOKEN:' —" \
        "A header with punctuation right after the stem is warned about"
    command printf 'before\n# setup-glab: GITLAB_TOKEN (v3\n' >"$TEST_HOME/.bashrc"
    output=$(_run_setup_glab_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "A header ending at (v3 is the current block, not a leftover"
    assert_equals "1" "$(command grep -c '# setup-glab: GITLAB_TOKEN' "$TEST_HOME/.bashrc")" \
        "No duplicate v3 block is appended beside a bare (v3 header"
    command printf 'before\n# setup-glab: GITLAB_TOKEN(v3, unspaced)\n' >"$TEST_HOME/.bashrc"
    output=$(_run_setup_glab_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "An unspaced (v3 header is the current block, not a leftover"
    assert_equals "1" "$(command grep -c '# setup-glab: GITLAB_TOKEN' "$TEST_HOME/.bashrc")" \
        "No duplicate v3 block is appended beside an unspaced (v3 header"
}

run_test_with_setup test_glab_punctuated_and_bare_v3_headers "#1928: punctuated headers warn; bare (v3 is v3"

generate_report
