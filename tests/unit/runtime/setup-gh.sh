#!/usr/bin/env bash
# Unit tests for lib/runtime/commands/setup-gh
# Tests GitHub CLI authentication and xtrace safety

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "Setup-GH Command Tests"

# Path to the script under test
SETUP_GH_SCRIPT="$PROJECT_ROOT/lib/runtime/commands/setup-gh"

# Setup function - runs before each test (overrides framework setup)
setup() {
    local unique_id
    unique_id="$$-$(date +%s%N)"
    export TEST_TEMP_DIR="$TEST_SCRATCH_BASE/test-setup-gh-$unique_id"
    mkdir -p "$TEST_TEMP_DIR"

    export TEST_HOME="$TEST_TEMP_DIR/home"
    mkdir -p "$TEST_HOME"
}

# Teardown function - runs after each test (overrides framework teardown)
teardown() {
    command rm -rf "${TEST_TEMP_DIR:-}" 2>/dev/null || true
    unset TEST_TEMP_DIR TEST_HOME 2>/dev/null || true
    unset GITHUB_TOKEN 2>/dev/null || true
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
    assert_file_contains "$SETUP_GH_SCRIPT" "set -euo pipefail" \
        "setup-gh should use strict mode"
}

# Test: No unconditional { set -x; } pattern
test_no_unconditional_set_x() {
    assert_file_not_contains "$SETUP_GH_SCRIPT" '{ set -x; }' \
        "setup-gh should not contain unconditional { set -x; }"
}

# Test: Auth block saves xtrace state
test_auth_block_saves_xtrace() {
    assert_file_contains "$SETUP_GH_SCRIPT" 'set +o | command grep xtrace' \
        "Auth block should save xtrace state"
}

# Test: Auth block disables xtrace
test_auth_block_disables_xtrace() {
    assert_file_contains "$SETUP_GH_SCRIPT" '{ set +x; } 2>/dev/null' \
        "Auth block should disable xtrace safely"
}

# Test: Auth block restores xtrace
test_auth_block_restores_xtrace() {
    assert_file_contains "$SETUP_GH_SCRIPT" 'eval "$_xt"' \
        "Auth block should restore xtrace state"
}

# Test: Helper functions are defined
test_helper_functions_defined() {
    assert_file_contains "$SETUP_GH_SCRIPT" '_info()' \
        "_info helper should be defined"
    assert_file_contains "$SETUP_GH_SCRIPT" '_ok()' \
        "_ok helper should be defined"
    assert_file_contains "$SETUP_GH_SCRIPT" '_skip()' \
        "_skip helper should be defined"
}

# ---------------------------------------------------------------------------
# Functional tests: Skip when gh not installed
# ---------------------------------------------------------------------------

# Test: Skips when gh is not installed
test_skip_when_gh_missing() {
    assert_file_contains "$SETUP_GH_SCRIPT" 'command -v gh' \
        "Should check if gh CLI is installed"
    assert_file_contains "$SETUP_GH_SCRIPT" 'gh CLI not installed' \
        "Should print skip message when gh not installed"
}

# Test: Checks gh auth status before authenticating
test_checks_auth_status() {
    assert_file_contains "$SETUP_GH_SCRIPT" 'gh auth status' \
        "Should check gh auth status before authenticating"
}

# Test: Skips when already authenticated
test_skip_when_already_authenticated() {
    assert_file_contains "$SETUP_GH_SCRIPT" 'gh already authenticated' \
        "Should skip when already authenticated"
}

# ---------------------------------------------------------------------------
# Functional tests: Token handling
# ---------------------------------------------------------------------------

# Test: Token sanitization strips whitespace
test_token_sanitization() {
    assert_file_contains "$SETUP_GH_SCRIPT" "tr -d '\\[:space:\\]'" \
        "Should strip whitespace from token"
}

# Test: Token piped via stdin (not in process args)
test_token_piped_via_stdin() {
    assert_file_contains "$SETUP_GH_SCRIPT" 'printf.*token.*|.*gh auth login --with-token' \
        "Token should be piped via stdin to gh auth login"
}

# Test: Handles missing GITHUB_TOKEN gracefully
test_missing_token_graceful() {
    assert_file_contains "$SETUP_GH_SCRIPT" 'GITHUB_TOKEN not set' \
        "Should print info when GITHUB_TOKEN not set"
}

# ---------------------------------------------------------------------------
# Functional tests: _persist_token
# ---------------------------------------------------------------------------

# Test: _persist_token function is defined
test_persist_token_defined() {
    assert_file_contains "$SETUP_GH_SCRIPT" '_persist_token()' \
        "_persist_token function should be defined"
}

# Test: _persist_token uses marker to avoid duplicates
test_persist_token_marker() {
    assert_file_contains "$SETUP_GH_SCRIPT" '# setup-gh: GITHUB_TOKEN' \
        "_persist_token should use a marker comment"
    assert_file_contains "$SETUP_GH_SCRIPT" 'grep -qE "$_V3_HEADER_RE"' \
        "_persist_token should check for the v3 header via the shared predicate"
}

# Test: _persist_token writes to bashrc
test_persist_token_writes_bashrc() {
    # Source just the _persist_token function and test it
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '/^_HEADER_STEM=/p;/^_V3_HEADER_RE=/p;/^_persist_token()/,/^}/p' "$SETUP_GH_SCRIPT" >"$func_script"

    (
        set -euo pipefail
        export HOME="$TEST_HOME"
        touch "$HOME/.bashrc"
        source "$func_script"
        _persist_token
    )

    assert_file_contains "$TEST_HOME/.bashrc" "# setup-gh: GITHUB_TOKEN" \
        "bashrc should contain the marker"
    assert_file_contains "$TEST_HOME/.bashrc" "gh auth token" \
        "bashrc should contain gh auth token command"
}

# Test: _persist_token is idempotent (no duplicates)
test_persist_token_idempotent() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '/^_HEADER_STEM=/p;/^_V3_HEADER_RE=/p;/^_persist_token()/,/^}/p' "$SETUP_GH_SCRIPT" >"$func_script"

    (
        set -euo pipefail
        export HOME="$TEST_HOME"
        touch "$HOME/.bashrc"
        source "$func_script"
        _persist_token
        _persist_token
    )

    local marker_count
    marker_count=$(command grep -c "# setup-gh: GITHUB_TOKEN" "$TEST_HOME/.bashrc" || echo "0")
    assert_equals "1" "$marker_count" "Marker should appear exactly once after two calls"
}

# ---------------------------------------------------------------------------
# Functional tests: Xtrace safety in auth block
# ---------------------------------------------------------------------------

# Test: Auth block does not leak token in xtrace
test_auth_no_token_leak() {
    # Verify the pattern: save xtrace, disable, do auth, restore
    # This is a static check of the code sequence
    local script_content
    script_content=$(command cat "$SETUP_GH_SCRIPT")

    # Check the pattern exists: _xt save, set +x, gh auth login, eval restore
    assert_contains "$script_content" '_xt=$(set +o | command grep xtrace)' \
        "Should save xtrace state before auth"
    assert_contains "$script_content" '{ set +x; } 2>/dev/null' \
        "Should disable xtrace before auth"

    # Verify the order: save comes before disable, which comes before auth
    local save_line disable_line auth_line restore_line
    # Use main() as anchor to skip the OP cache block which also has xtrace patterns
    local main_line
    main_line=$(command grep -n '^main()' "$SETUP_GH_SCRIPT" | command head -1 | command cut -d: -f1)
    save_line=$(command sed -n "${main_line},\$p" "$SETUP_GH_SCRIPT" | command grep -n '_xt=$(set +o | command grep xtrace)' | command head -1 | command cut -d: -f1)
    save_line=$((main_line + save_line - 1))
    disable_line=$(command sed -n "${main_line},\$p" "$SETUP_GH_SCRIPT" | command grep -n '{ set +x; } 2>/dev/null' | command head -1 | command cut -d: -f1)
    disable_line=$((main_line + disable_line - 1))
    auth_line=$(command grep -n 'gh auth login --with-token' "$SETUP_GH_SCRIPT" | command head -1 | command cut -d: -f1)
    # Early returns restore xtrace too, so take the first restore after login
    restore_line=$(command sed -n "${auth_line},\$p" "$SETUP_GH_SCRIPT" | command grep -n 'eval "$_xt"' | command head -1 | command cut -d: -f1)
    restore_line=$((auth_line + restore_line - 1))
    # The region must open before main() first expands the token (#1468)
    local deref_line
    deref_line=$(command sed -n "${main_line},\$p" "$SETUP_GH_SCRIPT" | command grep -n '\$GITHUB_TOKEN\|\${GITHUB_TOKEN' | command head -1 | command cut -d: -f1)
    deref_line=$((main_line + deref_line - 1))

    # Verify correct ordering
    assert_true [ "$save_line" -lt "$disable_line" ] \
        "Xtrace save should come before disable"
    assert_true [ "$disable_line" -lt "$deref_line" ] \
        "Xtrace disable should come before the first GITHUB_TOKEN expansion in main()"
    assert_true [ "$disable_line" -lt "$auth_line" ] \
        "Xtrace disable should come before auth login"
    assert_true [ "$auth_line" -lt "$restore_line" ] \
        "Auth login should come before xtrace restore"
}

# Test: Verification step after authentication
test_verification_after_auth() {
    assert_file_contains "$SETUP_GH_SCRIPT" 'gh auth status' \
        "Should verify authentication after login"
    assert_file_contains "$SETUP_GH_SCRIPT" 'gh authenticated' \
        "Should report successful authentication"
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
run_test_with_setup test_skip_when_gh_missing "Skips when gh CLI not installed"
run_test_with_setup test_checks_auth_status "Checks gh auth status before authenticating"
run_test_with_setup test_skip_when_already_authenticated "Skips when already authenticated"
run_test_with_setup test_token_sanitization "Token sanitization strips whitespace"
run_test_with_setup test_token_piped_via_stdin "Token piped via stdin not in process args"
run_test_with_setup test_missing_token_graceful "Handles missing GITHUB_TOKEN gracefully"
run_test_with_setup test_persist_token_defined "_persist_token function is defined"
run_test_with_setup test_persist_token_marker "_persist_token uses marker to avoid duplicates"
run_test_with_setup test_persist_token_writes_bashrc "_persist_token writes to bashrc"
run_test_with_setup test_persist_token_idempotent "_persist_token is idempotent"

# ---------------------------------------------------------------------------
# OP secrets cache sourcing (via _wait-for-op-cache helper)
# ---------------------------------------------------------------------------

# Test: Script sources _wait-for-op-cache helper
test_sources_wait_for_op_cache() {
    assert_file_contains "$SETUP_GH_SCRIPT" '_wait-for-op-cache' \
        "setup-gh should source _wait-for-op-cache helper"
}

# Test: Script does NOT contain inline OP cache block (regression guard)
test_no_inline_op_cache() {
    assert_file_not_contains "$SETUP_GH_SCRIPT" '/dev/shm/op-secrets-cache' \
        "setup-gh should NOT contain inline /dev/shm/op-secrets-cache reference"
}

# ---------------------------------------------------------------------------
# Input validation tests
# ---------------------------------------------------------------------------

# Test: _warn helper is defined
test_warn_defined() {
    assert_file_contains "$SETUP_GH_SCRIPT" '_warn()' \
        "_warn helper should be defined"
}

# Test: _validate_token function is defined
test_validate_token_defined() {
    assert_file_contains "$SETUP_GH_SCRIPT" '_validate_token()' \
        "_validate_token function should be defined"
}

# Test: _validate_token accepts valid token
test_validate_token_accepts_valid() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '1,/^# ---.*Source OP/p' "$SETUP_GH_SCRIPT" | command head -n -1 >"$func_script"

    local exit_code=0
    (
        set -euo pipefail
        source "$func_script"
        _validate_token "ghp_abcdef123456" "GITHUB_TOKEN"
    ) 2>/dev/null || exit_code=$?

    assert_equals "0" "$exit_code" "_validate_token should accept a valid token"
}

# Test: _validate_token rejects short token
test_validate_token_rejects_short() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '1,/^# ---.*Source OP/p' "$SETUP_GH_SCRIPT" | command head -n -1 >"$func_script"

    local exit_code=0
    (
        set -euo pipefail
        source "$func_script"
        _validate_token "ab" "GITHUB_TOKEN"
    ) 2>/dev/null || exit_code=$?

    assert_equals "1" "$exit_code" "_validate_token should reject token shorter than 4 chars"
}

# Test: _validate_token rejects token with control characters
test_validate_token_rejects_control_chars() {
    local func_script="$TEST_TEMP_DIR/func.sh"
    command sed -n '1,/^# ---.*Source OP/p' "$SETUP_GH_SCRIPT" | command head -n -1 >"$func_script"

    local exit_code=0
    (
        set -euo pipefail
        source "$func_script"
        _validate_token $'ghp_\nmalicious' "GITHUB_TOKEN"
    ) 2>/dev/null || exit_code=$?

    assert_equals "1" "$exit_code" "_validate_token should reject token with newlines"
}

# Test: main calls _validate_token before auth
test_main_validates_token() {
    assert_file_contains "$SETUP_GH_SCRIPT" '_validate_token "$token" "GITHUB_TOKEN"' \
        "main should validate token before authenticating"
}

# ---------------------------------------------------------------------------
# Behavioral tests: login runs with GITHUB_TOKEN/GH_TOKEN cleared (#1457)
# ---------------------------------------------------------------------------

# Install a stub gh in $TEST_TEMP_DIR/bin. Every invocation appends one line to
# $TEST_TEMP_DIR/gh.calls: argv plus whether GITHUB_TOKEN/GH_TOKEN were set in
# its env. Like real gh, `auth login` is refused while either token is set.
# `auth status` fails until a login succeeds. $1=fail makes every login fail.
# `auth token` prints a stored token distinct from the env one.
_install_stub_gh() {
    local mode="${1:-ok}"
    mkdir -p "$TEST_TEMP_DIR/bin"
    command cat >"$TEST_TEMP_DIR/bin/gh" <<STUB
#!/bin/bash
state="$TEST_TEMP_DIR"
STUB
    command cat >>"$TEST_TEMP_DIR/bin/gh" <<'STUB'
printf '%s GITHUB_TOKEN=%s GH_TOKEN=%s\n' "$*" \
    "${GITHUB_TOKEN:+set}" "${GH_TOKEN:+set}" >>"$state/gh.calls"
case "$*" in
    *"auth status"*) [ -f "$state/gh.loggedin" ] ;;
    *"auth token"*) echo "gho_fake_stored_token_5555555555" ;;
    *"auth login"*)
        command cat >"$state/gh.stdin"
        if [ -n "${GITHUB_TOKEN:-}" ] || [ -n "${GH_TOKEN:-}" ]; then
            echo "The value of the GITHUB_TOKEN environment variable is being used for authentication." >&2
            exit 1
        fi
STUB
    if [ "$mode" = "fail" ]; then
        printf '        echo "error validating token" >&2\n        exit 1 ;;\n' >>"$TEST_TEMP_DIR/bin/gh"
    else
        printf '        touch "$state/gh.loggedin"\n        exit 0 ;;\n' >>"$TEST_TEMP_DIR/bin/gh"
    fi
    command cat >>"$TEST_TEMP_DIR/bin/gh" <<'STUB'
    *) exit 0 ;;
esac
STUB
    chmod +x "$TEST_TEMP_DIR/bin/gh"
}

# Run setup-gh against the stub. BASH_ENV is unset (it rebuilds PATH on
# non-interactive bash and would bypass the stub); the loaded flags keep the
# host's .env.secrets / OP cache out of the run. GH_TOKEN is set too, so the
# stub refuses the login unless setup-gh clears BOTH variables.
_run_setup_gh() {
    command env -u BASH_ENV \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        GITHUB_TOKEN="ghp_fake_token_for_testing_1234567890" \
        GH_TOKEN="ghp_fake_gh_token_for_testing_0987654321" \
        bash "$SETUP_GH_SCRIPT" 2>&1
}

# Guard every behavioral test: the stub must have been the gh that ran, and the
# login must have reached it with no token in its env. A stub bypassed via PATH,
# or a fall-through to the real gh, leaves the log empty and fails here.
_assert_stub_login_without_env_token() {
    local calls=""
    [ -f "$TEST_TEMP_DIR/gh.calls" ] && calls=$(command cat "$TEST_TEMP_DIR/gh.calls")
    assert_not_empty "$calls" "Stub gh call log must be non-empty (stub was invoked)"
    # Whole-line match: a substring would also accept "GH_TOKEN=set".
    local login_line
    login_line=$(printf '%s\n' "$calls" | command grep -F 'auth login' || true)
    assert_equals "auth login --with-token GITHUB_TOKEN= GH_TOKEN=" "$login_line" \
        "gh auth login --with-token must run once, with GITHUB_TOKEN and GH_TOKEN cleared"
}

test_login_clears_env_token() {
    _install_stub_gh ok

    local output rc=0
    output=$(_run_setup_gh) || rc=$?

    _assert_stub_login_without_env_token
    assert_equals "0" "$rc" "setup-gh should succeed when login runs without env token"
    assert_contains "$output" "gh authenticated" "Post-login verify should pass"
    assert_not_contains "$output" "environment variable is being used" "gh must not refuse login"
    assert_equals "ghp_fake_token_for_testing_1234567890" "$(command cat "$TEST_TEMP_DIR/gh.stdin")" \
        "Token should be piped to gh on stdin"
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-gh: GITHUB_TOKEN" \
        "_persist_token should run on the login path"
}

test_login_failure_reported() {
    _install_stub_gh fail

    local output rc=0
    output=$(_run_setup_gh) || rc=$?

    _assert_stub_login_without_env_token
    assert_equals "1" "$rc" "setup-gh should return gh's exit code when gh rejects the token"
    assert_contains "$output" "gh auth login failed" "Login failure should be reported"
    assert_not_contains "$output" "gh authenticated" "Must not claim success after a failed login"
}

# Under bash -x no token may appear anywhere in the trace (#1468): not in the
# sanitize/validate steps before the login, not in the login itself. The fail
# path must also restore xtrace before it warns.
test_xtrace_no_token_leak() {
    local mode output
    for mode in ok fail; do
        command rm -rf "$TEST_TEMP_DIR/bin" "$TEST_TEMP_DIR"/gh.*
        _install_stub_gh "$mode"
        output=$(command env -u BASH_ENV \
            HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
            _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
            GITHUB_TOKEN="ghp_fake_token_for_testing_1234567890" \
            bash -x "$SETUP_GH_SCRIPT" 2>&1) || true
        _assert_stub_login_without_env_token
        # A trace that never got past startup would pass the leak check vacuously
        assert_contains "$output" "+ main" "[$mode] trace should be non-empty and enter main"
        assert_contains "$output" "authenticating gh CLI" "[$mode] trace should reach the login"
        assert_not_contains "$output" "ghp_fake_token_for_testing_1234567890" \
            "[$mode] token must not appear anywhere in the xtrace"
        if [ "$mode" = "fail" ]; then
            assert_contains "$output" "+ _warn 'gh auth login failed" \
                "[fail] xtrace should be restored before the failure warning"
        else
            assert_contains "$output" "+ _persist_token" \
                "[ok] xtrace should be restored after the login"
        fi
    done
}

# Already authenticated with GITHUB_TOKEN unset: the token read back from
# `gh auth token` and exported must stay out of the trace too.
test_xtrace_no_stored_token_leak() {
    local output
    _install_stub_gh ok
    touch "$TEST_TEMP_DIR/gh.loggedin"
    output=$(command env -u BASH_ENV -u GITHUB_TOKEN -u GH_TOKEN \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash -x "$SETUP_GH_SCRIPT" 2>&1) || true
    # #1711: the already-authenticated path no longer reads the token at all —
    # export happens (if ever) in the persisted bashrc snippet, not here.
    assert_file_not_contains "$TEST_TEMP_DIR/gh.calls" "auth token" \
        "Already-authenticated path must not read the token (#1711)"
    assert_contains "$output" "gh already authenticated" "Should take the already-authenticated path"
    assert_contains "$output" "+ _persist_token" "xtrace should be restored before _persist_token"
    assert_not_contains "$output" "gho_fake_stored_token_5555555555" \
        "Stored token must not appear anywhere in the xtrace"

    # Restart case: already authenticated AND GITHUB_TOKEN injected. The
    # emptiness check on the already-authenticated branch expands it.
    output=$(command env -u BASH_ENV -u GH_TOKEN \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        GITHUB_TOKEN="ghp_fake_token_for_testing_1234567890" \
        bash -x "$SETUP_GH_SCRIPT" 2>&1) || true
    assert_contains "$output" "gh already authenticated" "[env set] should take the already-authenticated path"
    assert_contains "$output" "+ _persist_token" "[env set] xtrace should be restored before _persist_token"
    assert_not_contains "$output" "ghp_fake_token_for_testing_1234567890" \
        "[env set] env token must not appear anywhere in the xtrace"
}

# The no-token and invalid-token returns must restore xtrace too. Without the
# restore the trace ends at the `_xt=` save; with it, the traced `_info` (no
# token) or `return 0` (invalid token) follows.
test_xtrace_restored_on_early_returns() {
    local output after
    _install_stub_gh ok
    output=$(command env -u BASH_ENV -u GITHUB_TOKEN -u GH_TOKEN \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash -x "$SETUP_GH_SCRIPT" 2>&1) || true
    assert_contains "$output" "+ _info 'GITHUB_TOKEN not set" \
        "[no-token] xtrace should be restored before the help message"

    # Sanitizes to "zq9" (too short), so _validate_token rejects it
    output=$(command env -u BASH_ENV -u GH_TOKEN \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        GITHUB_TOKEN="zq9 " \
        bash -x "$SETUP_GH_SCRIPT" 2>&1) || true
    assert_contains "$output" "GITHUB_TOKEN is too short" "[invalid] should take the validate-fail path"
    assert_not_contains "$output" "zq9" "[invalid] token must not appear anywhere in the xtrace"
    # Anchor on what follows the warning, not the last line, so later trailing
    # trace output cannot break it
    after=$(printf '%s\n' "$output" | command sed -n '/GITHUB_TOKEN is too short/,$p')
    assert_contains "$after" "+ return 0" "[invalid] xtrace should be restored before the return"
}

# The restores must put back the caller's state, not force xtrace on: an
# untraced run (the normal case) must produce no trace lines after them.
test_xtrace_stays_off_when_untraced() {
    local output
    _install_stub_gh ok
    output=$(command env -u BASH_ENV -u GITHUB_TOKEN -u GH_TOKEN \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash "$SETUP_GH_SCRIPT" 2>&1) || true
    assert_contains "$output" "GITHUB_TOKEN not set" "[no-token] should take the no-token path"
    assert_not_contains "$output" "+ _info" "[no-token] untraced run must stay untraced after the restore"

    output=$(command env -u BASH_ENV -u GH_TOKEN \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        GITHUB_TOKEN="zq9 " \
        bash "$SETUP_GH_SCRIPT" 2>&1) || true
    assert_contains "$output" "GITHUB_TOKEN is too short" "[invalid] should take the validate-fail path"
    assert_not_contains "$output" "+ return 0" "[invalid] untraced run must stay untraced after the restore"

    # Login path, then (now logged in) the already-authenticated path
    output=$(command env -u BASH_ENV -u GH_TOKEN \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        GITHUB_TOKEN="ghp_fake_token_for_testing_1234567890" \
        bash "$SETUP_GH_SCRIPT" 2>&1) || true
    assert_contains "$output" "gh authenticated" "[login] should take the login path"
    assert_not_contains "$output" "+ _persist_token" "[login] untraced run must stay untraced after the restore"

    assert_file_exists "$TEST_TEMP_DIR/gh.loggedin" "[already-authed] stub should now report logged in"
    output=$(command env -u BASH_ENV -u GITHUB_TOKEN -u GH_TOKEN \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash "$SETUP_GH_SCRIPT" 2>&1) || true
    assert_contains "$output" "already authenticated" "[already-authed] should take the already-authenticated path"
    assert_not_contains "$output" "+ _persist_token" "[already-authed] untraced run must stay untraced after the restore"
}

run_test_with_setup test_login_clears_env_token "Login runs with env tokens cleared and persists"
run_test_with_setup test_login_failure_reported "Failed login is reported with non-zero exit"
run_test_with_setup test_xtrace_no_token_leak "Whole xtrace is token-free on login, restored on failure"
run_test_with_setup test_xtrace_no_stored_token_leak "Already-authenticated path keeps stored token out of xtrace"
run_test_with_setup test_xtrace_restored_on_early_returns "No-token and invalid-token returns restore xtrace"
run_test_with_setup test_xtrace_stays_off_when_untraced "Restores leave an untraced run untraced"

run_test_with_setup test_warn_defined "_warn helper is defined"
run_test_with_setup test_validate_token_defined "_validate_token function is defined"
run_test_with_setup test_validate_token_accepts_valid "_validate_token accepts valid token"
run_test_with_setup test_validate_token_rejects_short "_validate_token rejects short token"
run_test_with_setup test_validate_token_rejects_control_chars "_validate_token rejects control characters"
run_test_with_setup test_main_validates_token "main validates token before auth"

run_test_with_setup test_sources_wait_for_op_cache "Script sources _wait-for-op-cache helper"
run_test_with_setup test_no_inline_op_cache "No inline OP cache block (regression guard)"
run_test_with_setup test_auth_no_token_leak "Auth block does not leak token in xtrace"
run_test_with_setup test_verification_after_auth "Verification step after authentication"

# Generate test report
# ---------------------------------------------------------------------------
# #1711: forge token export — the persisted bashrc snippet only copies the
# token into shells when gh holds its own stored token (or the operator forces
# it), so an external credential provider's token never lands in every env.
# ---------------------------------------------------------------------------

# Source the persisted ~/.bashrc in a clean shell and print GITHUB_TOKEN.
_shell_token() {
    command env -i BASH_ENV= HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" "$@" \
        bash -c '. "$HOME/.bashrc" >/dev/null 2>&1; printf "%s" "${GITHUB_TOKEN:-<unset>}"'
}

_run_setup_gh_authed() {
    _install_stub_gh ok
    touch "$TEST_TEMP_DIR/gh.loggedin"
    command env -u BASH_ENV -u GITHUB_TOKEN -u GH_TOKEN \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 "$@" \
        bash "$SETUP_GH_SCRIPT" 2>&1
}

test_provider_auth_does_not_export_token() {
    local output
    output=$(_run_setup_gh_authed) || true
    assert_contains "$output" "not exporting GITHUB_TOKEN into shells" \
        "Provider-authenticated gh should log why the token is not exported"
    assert_contains "$output" "set FORGE_TOKEN_EXPORT=true to opt in, or pass it to one command: GITHUB_TOKEN=\"\$(gh auth token)\" cmd" \
        "The skip names both the opt-in and the point-of-use alternative"
    assert_equals "<unset>" "$(_shell_token)" \
        "A shell must not get GITHUB_TOKEN when gh has no stored token"
}

# Emulate the editor env probe (the devcontainers CLI's userEnvProbe default,
# `bash -lic env`, which reaches ~/.bashrc) in a clean env and classify its
# GITHUB_TOKEN as none / stub / other. No login profile is read, and the
# wrapper rcfile re-pins PATH to the stub before sourcing the test ~/.bashrc:
# the image's /etc/profile and /etc/bash.bashrc rebuild PATH, which would run
# the container's real gh and put a real token into the probe output. The
# value itself is never printed, so a failing assertion cannot echo a secret.
_probe_token() {
    local line probe_rc="$TEST_TEMP_DIR/probe.rc"
    printf 'PATH=%q\n. "$HOME/.bashrc"\n' "$TEST_TEMP_DIR/bin:/usr/bin:/bin" >"$probe_rc"
    line=$(command env -i BASH_ENV= HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" "$@" \
        bash --noprofile --rcfile "$probe_rc" -ic env </dev/null 2>/dev/null |
        command grep '^GITHUB_TOKEN=' || true)
    case "$line" in
        "") echo none ;;
        "GITHUB_TOKEN=gho_fake_stored_token_5555555555") echo stub ;;
        *) echo other ;;
    esac
}

# #1893: a gh-stored token (this script's own login flow) is no longer copied
# into shells by default — the editor env probe would replay it as host argv.
test_stored_token_not_exported_by_default() {
    _run_setup_gh_authed >/dev/null || true
    mkdir -p "$TEST_HOME/.config/gh"
    printf 'github.com:\n    oauth_token: gho_x\n' >"$TEST_HOME/.config/gh/hosts.yml"
    assert_equals "<unset>" "$(_shell_token)" \
        "A gh-stored token is not exported to shells by default"
    assert_equals "<unset>" "$(_shell_token FORGE_TOKEN_EXPORT=auto)" \
        "FORGE_TOKEN_EXPORT=auto does not export"
    assert_equals "<unset>" "$(_shell_token FORGE_TOKEN_EXPORT=false)" \
        "FORGE_TOKEN_EXPORT=false does not export"
    assert_equals "none" "$(_probe_token)" \
        "The editor env probe carries no GITHUB_TOKEN"
    # Control: the same probe does see an opted-in export, so "none" above is
    # the snippet's decision, not a probe that never reads .bashrc.
    assert_equals "stub" "$(_probe_token FORGE_TOKEN_EXPORT=true)" \
        "Control: the probe sees the stub token when FORGE_TOKEN_EXPORT=true"
}

test_force_export_without_stored_token() {
    local output
    output=$(_run_setup_gh_authed FORGE_TOKEN_EXPORT=true) || true
    assert_not_contains "$output" "not exporting GITHUB_TOKEN" \
        "FORGE_TOKEN_EXPORT=true should not log the skip"
    assert_equals "gho_fake_stored_token_5555555555" "$(_shell_token FORGE_TOKEN_EXPORT=true)" \
        "FORGE_TOKEN_EXPORT=true exports even without a stored token"
}

test_legacy_snippet_migrated() {
    command cat >"$TEST_HOME/.bashrc" <<'RC'
before
# setup-gh: GITHUB_TOKEN
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    export GITHUB_TOKEN=$(gh auth token 2>/dev/null | tr -d '[:space:]')
fi
after
RC
    _run_setup_gh_authed >/dev/null || true
    assert_file_not_contains "$TEST_HOME/.bashrc" 'if command -v gh >/dev/null 2>&1 && gh auth status' \
        "The pre-#1711 unconditional export block should be removed"
    assert_file_contains "$TEST_HOME/.bashrc" "before" "Surrounding bashrc content is preserved (before)"
    assert_file_contains "$TEST_HOME/.bashrc" "after" "Surrounding bashrc content is preserved (after)"
    assert_equals "1" "$(command grep -c '^# setup-gh: GITHUB_TOKEN' "$TEST_HOME/.bashrc")" \
        "Exactly one setup-gh block remains"
    _run_setup_gh_authed >/dev/null || true
    assert_equals "1" "$(command grep -c '^# setup-gh: GITHUB_TOKEN' "$TEST_HOME/.bashrc")" \
        "Re-running is idempotent"
}

run_test_with_setup test_provider_auth_does_not_export_token "#1711: provider-authenticated gh leaves GITHUB_TOKEN out of shells"
run_test_with_setup test_stored_token_not_exported_by_default "#1893: gh-stored token not exported by default; probe shell is token-free"
run_test_with_setup test_force_export_without_stored_token "#1711: FORGE_TOKEN_EXPORT=true forces the export"
run_test_with_setup test_legacy_snippet_migrated "#1711: pre-#1711 bashrc export block migrated, idempotently"

# The exact v2 (#1711) block setup-gh appended before #1893, as persisted in
# an existing $HOME (a blank line, then the block).
_write_gh_v2_rc() {
    command cat >"$TEST_HOME/.bashrc" <<'RC'
before

# setup-gh: GITHUB_TOKEN (v2, #1711; FORGE_TOKEN_EXPORT=true|false|auto)
if [ -z "${GITHUB_TOKEN:-}" ] && [ "${FORGE_TOKEN_EXPORT:-auto}" != "false" ] && command -v gh >/dev/null 2>&1; then
    if [ "${FORGE_TOKEN_EXPORT:-auto}" = "true" ] || command grep -qs 'oauth_token:' "${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/gh}/hosts.yml"; then
        gh auth status >/dev/null 2>&1 && export GITHUB_TOKEN=$(gh auth token 2>/dev/null | tr -d '[:space:]')
    fi
fi
after
RC
}

# #1893: re-running setup-gh replaces a persisted v2 block with v3, so a
# persisted $HOME stops exporting a stored token into probe shells.
test_v2_snippet_migrated() {
    _write_gh_v2_rc
    mkdir -p "$TEST_HOME/.config/gh"
    printf 'github.com:\n    oauth_token: gho_x\n' >"$TEST_HOME/.config/gh/hosts.yml"
    _install_stub_gh ok
    touch "$TEST_TEMP_DIR/gh.loggedin"
    assert_equals "stub" "$(_probe_token)" \
        "Precondition: the v2 block exports a stored token into the probe by default"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_contains "$output" "removed v2 (#1711) token snippet" \
        "The v2 removal is reported"
    assert_file_not_contains "$TEST_HOME/.bashrc" "(v2, #1711" "The v2 block is removed"
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-gh: GITHUB_TOKEN (v3" "The v3 block is appended"
    assert_equals "before|after" "$(command sed -n '1p;2p' "$TEST_HOME/.bashrc" | command paste -sd'|')" \
        "Surrounding content is kept and the blank line before the v2 block goes with it"
    assert_equals "1" "$(command grep -c '^# setup-gh: GITHUB_TOKEN' "$TEST_HOME/.bashrc")" \
        "Exactly one setup-gh block remains"
    assert_equals "<unset>" "$(_shell_token)" "A migrated \$HOME no longer exports the token"
    assert_equals "none" "$(_probe_token)" "The probe shell is token-free after migration"
    _run_setup_gh_authed >/dev/null || true
    assert_equals "1" "$(command grep -c '^# setup-gh: GITHUB_TOKEN' "$TEST_HOME/.bashrc")" \
        "Re-running is idempotent"
}

run_test_with_setup test_v2_snippet_migrated "#1893: v2 bashrc export block migrated to v3, idempotently"

# #1893: only the exact v2 block is removed — a hand-edited one is the
# operator's and is left in place (v3 is still appended alongside it).
test_v2_snippet_hand_edited_kept() {
    _write_gh_v2_rc
    command sed -i 's/^        gh auth status /        gh auth status --hostname github.com /' "$TEST_HOME/.bashrc"
    assert_file_contains "$TEST_HOME/.bashrc" "gh auth status --hostname github.com" \
        "Precondition: the v2 block is hand-edited"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_not_contains "$output" "removed v2 (#1711) token snippet" \
        "A hand-edited v2 block is not reported removed"
    assert_file_contains "$TEST_HOME/.bashrc" "(v2, #1711" "The hand-edited v2 block is left in place"
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-gh: GITHUB_TOKEN (v3" "The v3 block is still appended"
    # The kept block still exports, so the operator must be told.
    assert_contains "$output" "WARN: $TEST_HOME/.bashrc still has an older token block ('# setup-gh: GITHUB_TOKEN (v2" \
        "A surviving hand-edited v2 block is warned about"
    mkdir -p "$TEST_HOME/.config/gh"
    printf 'github.com:\n    oauth_token: gho_x\n' >"$TEST_HOME/.config/gh/hosts.yml"
    assert_equals "stub" "$(_probe_token)" \
        "The kept block still exports into the probe — which is why the warning exists"
}

run_test_with_setup test_v2_snippet_hand_edited_kept "#1893: hand-edited v2 block is left alone and warned about"

# #1893: a clean migration warns about nothing; a $HOME carrying both the
# pre-#1711 and v2 blocks loses both in one run.
test_legacy_and_v2_snippets_both_migrated() {
    _write_gh_legacy_rc
    command mv "$TEST_HOME/.bashrc" "$TEST_TEMP_DIR/legacy.rc"
    _write_gh_v2_rc
    command mv "$TEST_HOME/.bashrc" "$TEST_TEMP_DIR/v2.rc"
    command cat "$TEST_TEMP_DIR/legacy.rc" "$TEST_TEMP_DIR/v2.rc" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_contains "$output" "removed pre-#1711 token snippet" "The pre-#1711 block is removed"
    assert_contains "$output" "removed v2 (#1711) token snippet" "The v2 block is removed"
    assert_not_contains "$output" "still has an older token block" \
        "An exact migration warns about nothing"
    assert_equals "1" "$(command grep -c '^# setup-gh: GITHUB_TOKEN' "$TEST_HOME/.bashrc")" \
        "Only the v3 block remains"
}

# #1893: the script-level decision no longer reads hosts.yml — with a stored
# token present, default and auto both take the skip path.
test_stored_token_takes_skip_path() {
    _write_gh_v2_rc
    mkdir -p "$TEST_HOME/.config/gh"
    printf 'github.com:\n    oauth_token: gho_x\n' >"$TEST_HOME/.config/gh/hosts.yml"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_contains "$output" "not exporting GITHUB_TOKEN into shells" \
        "Default skips the export even with a stored token"
    assert_not_contains "$output" "still has an older token block" \
        "An exact v2 migration warns about nothing"
    output=$(_run_setup_gh_authed FORGE_TOKEN_EXPORT=auto) || true
    assert_contains "$output" "not exporting GITHUB_TOKEN into shells" \
        "FORGE_TOKEN_EXPORT=auto skips the export even with a stored token"
}

run_test_with_setup test_stored_token_takes_skip_path "#1893: stored token + default/auto takes the skip path"

_write_gh_legacy_rc() {
    command cat >"$TEST_HOME/.bashrc" <<'RC'
before
# setup-gh: GITHUB_TOKEN
if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    export GITHUB_TOKEN=$(gh auth token 2>/dev/null | tr -d '[:space:]')
fi
after
RC
}

# #1721: an older image without the shared helper must not fail setup-gh —
# the legacy block is simply left in place and the v3 block still appended.
test_legacy_snippet_helper_absent_is_noop() {
    _write_gh_legacy_rc
    local rc=0 output
    output=$(_run_setup_gh_authed TEST_MODE=1 RC_SNIPPET_LIB="$TEST_TEMP_DIR/missing-rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-gh succeeds when the rc-snippet helper is absent"
    assert_not_contains "$output" "removed pre-#1711" "Nothing is reported removed without the helper"
    assert_file_contains "$TEST_HOME/.bashrc" 'if command -v gh >/dev/null 2>&1 && gh auth status' \
        "Without the helper the legacy block is left untouched"
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-gh: GITHUB_TOKEN (v3" \
        "The v3 block is still appended without the helper"
    # #1893: the surviving (still-exporting) pre-#1711 block is warned about.
    assert_contains "$output" "WARN: $TEST_HOME/.bashrc still has an older token block ('# setup-gh: GITHUB_TOKEN' —" \
        "The surviving pre-#1711 block is warned about"
}

# #1721: RC_SNIPPET_LIB is honoured — proves the migration really goes through
# the shared helper, not a leftover inline copy.
test_legacy_snippet_uses_shared_helper() {
    _write_gh_legacy_rc
    local rc=0 output
    output=$(_run_setup_gh_authed TEST_MODE=1 RC_SNIPPET_LIB="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup exits 0 when the shared helper removes the block"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The shared helper reports the removal through setup-gh's logger"
    assert_file_not_contains "$TEST_HOME/.bashrc" 'if command -v gh >/dev/null 2>&1 && gh auth status' \
        "The shared helper removes the legacy block"
}

run_test_with_setup test_legacy_snippet_helper_absent_is_noop "#1721: rc-snippet helper absent degrades to a no-op"
run_test_with_setup test_legacy_snippet_uses_shared_helper "#1721: migration runs through the shared rc-snippet helper"

# #1721: when the in-place copy-back fails (rc truncated, cat errors), setup-gh
# still exits 0 and warns with the kept full copy and a restore command.
# The cat stub fails only when reading the helper's .bashrc.XXXXXX temp file,
# so setup-gh's own heredoc append still works. BASH_ENV is unset by the runner.
test_legacy_snippet_copy_back_failure_warns() {
    _write_gh_legacy_rc
    command mkdir -p "$TEST_TEMP_DIR/catstub"
    command cat >"$TEST_TEMP_DIR/catstub/cat" <<'STUB'
#!/bin/sh
case "$1" in *.bashrc.??????) exit 1 ;; esac
exec /bin/cat "$@"
STUB
    command chmod +x "$TEST_TEMP_DIR/catstub/cat"
    local rc=0 output kept
    output=$(_run_setup_gh_authed PATH="$TEST_TEMP_DIR/catstub:$TEST_TEMP_DIR/bin:$PATH" \
        TEST_MODE=1 RC_SNIPPET_LIB="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-gh still exits 0 when the copy-back fails"
    assert_contains "$output" "could not rewrite" "setup-gh warns about the failed rewrite"
    kept=$(printf '%s\n' "$output" | command sed -n "s/.*saved at \(.*\.bashrc\.[^ ]*\) — restore.*/\1/p")
    assert_file_exists "$kept" "The warning names a kept file that exists"
    assert_contains "$output" "cp '$kept'" "The warning includes a restore command for the kept file"
    assert_file_contains "$kept" "^before$" "The kept copy holds the surrounding content"
    assert_file_contains "$kept" "^after$" "The kept copy holds the trailing content"
}

run_test_with_setup test_legacy_snippet_copy_back_failure_warns "#1721: failed copy-back warns with the kept copy and a restore command"

# #1749: outside TEST_MODE, RC_SNIPPET_LIB is ignored — the helper is sourced
# in a process holding the forge token, so an env-named file must never load.
# The hostile file drops a marker and no-ops rc_remove_block; the legacy block
# being removed proves the real sibling helper ran instead (a silent no-op
# would also leave no marker, so the marker check alone cannot discriminate).
test_legacy_snippet_override_ignored_without_test_mode() {
    _write_gh_legacy_rc
    command cat >"$TEST_TEMP_DIR/hostile-rc-snippet.sh" <<HOSTILE
: >"$TEST_TEMP_DIR/hostile.sourced"
rc_remove_block() { return 1; }
HOSTILE
    local rc=0 output
    output=$(_run_setup_gh_authed TEST_MODE= RC_SNIPPET_LIB="$TEST_TEMP_DIR/hostile-rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-gh succeeds with RC_SNIPPET_LIB set outside TEST_MODE"
    assert_file_not_exists "$TEST_TEMP_DIR/hostile.sourced" \
        "RC_SNIPPET_LIB is not sourced without TEST_MODE=1"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The sibling rc-snippet helper is used instead of the override"
    assert_file_not_contains "$TEST_HOME/.bashrc" 'if command -v gh >/dev/null 2>&1 && gh auth status' \
        "The legacy block is removed by the real helper"
}

run_test_with_setup test_legacy_snippet_override_ignored_without_test_mode "#1749: RC_SNIPPET_LIB ignored outside TEST_MODE"

# #1752: an older helper that predates rc_remove_block_report must degrade to
# a no-op. The stub defines only rc_remove_block, and drops a marker if it is
# called: the guard must return before anything touches the rc file.
test_legacy_snippet_older_helper_without_report_is_noop() {
    _write_gh_legacy_rc
    command cat >"$TEST_TEMP_DIR/old-rc-snippet.sh" <<OLD
: >"$TEST_TEMP_DIR/old.sourced"
rc_remove_block() { : >"$TEST_TEMP_DIR/old.called"; return 0; }
OLD
    local rc=0 output
    output=$(_run_setup_gh_authed TEST_MODE=1 RC_SNIPPET_LIB="$TEST_TEMP_DIR/old-rc-snippet.sh") || rc=$?
    assert_equals "0" "$rc" "setup-gh succeeds with a helper lacking rc_remove_block_report"
    assert_file_exists "$TEST_TEMP_DIR/old.sourced" "The older helper was the one sourced"
    assert_file_not_exists "$TEST_TEMP_DIR/old.called" "The guard returns before rc_remove_block runs"
    assert_not_contains "$output" "command not found" "The missing report function is never invoked"
    assert_not_contains "$output" "removed pre-#1711" "Nothing is reported removed"
    assert_file_contains "$TEST_HOME/.bashrc" "^before$" "The rc file keeps its surrounding content"
}

run_test_with_setup test_legacy_snippet_older_helper_without_report_is_noop "#1752: older helper without the report function is a no-op"

# #1752: setup-gh passes its loggers to rc_remove_block_report in the right
# order. Asserts the exact prefixes: a swapped _info/_warn would still print
# "removed ..." / "could not rewrite ...", just under the wrong prefix.
test_legacy_snippet_report_uses_matching_loggers() {
    local lib="$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh" output
    _write_gh_legacy_rc
    output=$(_run_setup_gh_authed TEST_MODE=1 RC_SNIPPET_LIB="$lib") || true
    assert_contains "$output" "[setup-gh] removed pre-#1711 token snippet from" \
        "A removal is logged through _info (plain prefix)"
    assert_not_contains "$output" "WARN: removed pre-#1711" "A removal is never logged as a warning"

    _write_gh_legacy_rc
    command mkdir -p "$TEST_TEMP_DIR/catstub"
    command cat >"$TEST_TEMP_DIR/catstub/cat" <<'STUB'
#!/bin/sh
case "$1" in *.bashrc.??????) exit 1 ;; esac
exec /bin/cat "$@"
STUB
    command chmod +x "$TEST_TEMP_DIR/catstub/cat"
    output=$(_run_setup_gh_authed PATH="$TEST_TEMP_DIR/catstub:$TEST_TEMP_DIR/bin:$PATH" \
        TEST_MODE=1 RC_SNIPPET_LIB="$lib") || true
    assert_contains "$output" "[setup-gh] WARN: could not rewrite" \
        "A failed copy-back is logged through _warn (WARN: prefix)"
}

run_test_with_setup test_legacy_snippet_report_uses_matching_loggers "#1752: removal goes to _info, copy-back failure to _warn"

# ---------------------------------------------------------------------------
# #1750: the default (production) helper lookup — sibling, then /opt — with
# RC_SNIPPET_LIB unset and TEST_MODE off. The dev/CI image ships a real
# /opt/container-runtime/lib/rc-snippet.sh, which would mask a broken sibling
# path, so each test runs a scratch copy of setup-gh whose helper is a marker
# wrapper around the real one: the marker proves WHICH branch loaded it, the
# removed legacy block proves the real helper ran.
# ---------------------------------------------------------------------------
_RC_OPT_LITERAL="/opt/container-runtime/lib/rc-snippet.sh"

# Write a helper at $1 that drops marker $2 then sources the real helper.
_write_marker_helper() {
    command mkdir -p "$(command dirname "$1")"
    command cat >"$1" <<WRAP
: >"$2"
. "$PROJECT_ROOT/lib/runtime/lib/rc-snippet.sh"
WRAP
}

# Run setup-gh from script path $1 with the override path fully disabled.
_run_setup_gh_copy() {
    _install_stub_gh ok
    touch "$TEST_TEMP_DIR/gh.loggedin"
    command env -u BASH_ENV -u GITHUB_TOKEN -u GH_TOKEN -u RC_SNIPPET_LIB -u TEST_MODE \
        HOME="$TEST_HOME" PATH="$TEST_TEMP_DIR/bin:$PATH" \
        _ENV_SECRETS_LOADED=1 _OP_CACHE_LOADED=1 \
        bash "$1" 2>&1
}

test_legacy_snippet_sibling_lookup() {
    assert_file_exists "$(command dirname "$SETUP_GH_SCRIPT")/../lib/rc-snippet.sh" \
        "The source tree keeps rc-snippet.sh at commands/../lib (the sibling path)"
    command mkdir -p "$TEST_TEMP_DIR/rt/commands"
    command cp "$SETUP_GH_SCRIPT" "$TEST_TEMP_DIR/rt/commands/setup-gh"
    _write_marker_helper "$TEST_TEMP_DIR/rt/lib/rc-snippet.sh" "$TEST_TEMP_DIR/sibling.sourced"
    _write_gh_legacy_rc
    local rc=0 output
    output=$(_run_setup_gh_copy "$TEST_TEMP_DIR/rt/commands/setup-gh") || rc=$?
    assert_equals "0" "$rc" "setup-gh exits 0 via the sibling helper"
    assert_file_exists "$TEST_TEMP_DIR/sibling.sourced" \
        "The sibling commands/../lib/rc-snippet.sh is the helper that loads"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The sibling helper reports the removal"
    assert_file_not_contains "$TEST_HOME/.bashrc" 'if command -v gh >/dev/null 2>&1 && gh auth status' \
        "The sibling helper removes the legacy block"
    assert_file_contains "$TEST_HOME/.bashrc" "^before$" "Content before the block is preserved"
    assert_file_contains "$TEST_HOME/.bashrc" "^after$" "Content after the block is preserved"
}

test_legacy_snippet_opt_fallback() {
    # Must not contain the /opt literal itself, or the zero-count check can't see the rewrite.
    local fake_opt="$TEST_TEMP_DIR/fake-install-root/lib/rc-snippet.sh"
    local copy="$TEST_TEMP_DIR/rt/commands/setup-gh"
    assert_equals "1" "$(command grep -cF "$_RC_OPT_LITERAL" "$SETUP_GH_SCRIPT")" \
        "setup-gh names the installed helper path exactly once"
    command mkdir -p "$TEST_TEMP_DIR/rt/commands"
    command sed "s#$_RC_OPT_LITERAL#$fake_opt#" "$SETUP_GH_SCRIPT" >"$copy"
    assert_equals "0" "$(command grep -cF "$_RC_OPT_LITERAL" "$copy")" \
        "The scratch copy's /opt path is redirected to the fake install root"

    # Control: no sibling lib/ and no fake /opt helper — nothing reachable.
    _write_gh_legacy_rc
    local rc=0 output
    output=$(_run_setup_gh_copy "$copy") || rc=$?
    assert_equals "0" "$rc" "The scratch copy exits 0 with no helper reachable"
    assert_not_contains "$output" "removed pre-#1711" "Control: nothing removed without a helper"
    assert_file_contains "$TEST_HOME/.bashrc" 'if command -v gh >/dev/null 2>&1 && gh auth status' \
        "Control: the legacy block survives when no helper is reachable"

    _write_marker_helper "$fake_opt" "$TEST_TEMP_DIR/opt.sourced"
    _write_gh_legacy_rc
    rc=0
    output=$(_run_setup_gh_copy "$copy") || rc=$?
    assert_equals "0" "$rc" "setup-gh exits 0 via the /opt fallback"
    assert_file_exists "$TEST_TEMP_DIR/opt.sourced" \
        "The installed-path fallback is the helper that loads"
    assert_contains "$output" "removed pre-#1711 token snippet" \
        "The /opt fallback helper reports the removal"
    assert_file_not_contains "$TEST_HOME/.bashrc" 'if command -v gh >/dev/null 2>&1 && gh auth status' \
        "The /opt fallback helper removes the legacy block"
}

run_test_with_setup test_legacy_snippet_sibling_lookup "#1750: default lookup finds the sibling commands/../lib helper"
run_test_with_setup test_legacy_snippet_opt_fallback "#1750: default lookup falls back to /opt/container-runtime/lib"

run_test_with_setup test_legacy_and_v2_snippets_both_migrated "#1893: pre-#1711 and v2 blocks both removed in one run"

# #1928: the leftover warning matches edited headers, not just exact ones —
# an edited header defeats the exact removal, so the warning is all that's left.
test_legacy_header_trailing_space_warned() {
    _write_gh_legacy_rc
    command sed -i 's/^# setup-gh: GITHUB_TOKEN$/&   /' "$TEST_HOME/.bashrc"
    assert_equals "1" "$(command grep -c '^# setup-gh: GITHUB_TOKEN   $' "$TEST_HOME/.bashrc")" \
        "Precondition: the pre-#1711 header has trailing whitespace"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_not_contains "$output" "removed pre-#1711 token snippet" \
        "A header-edited pre-#1711 block is not reported removed"
    assert_contains "$output" "WARN: $TEST_HOME/.bashrc still has an older token block ('# setup-gh: GITHUB_TOKEN' —" \
        "A trailing-whitespace pre-#1711 header is warned about, quoted trimmed"
}

test_v2_header_appended_comment_warned() {
    _write_gh_v2_rc
    command sed -i 's/^\(# setup-gh: GITHUB_TOKEN (v2.*\)$/  \1 # keep\x07/' "$TEST_HOME/.bashrc"
    assert_equals "1" "$(command grep -c '^  # setup-gh: GITHUB_TOKEN (v2.* # keep' "$TEST_HOME/.bashrc")" \
        "Precondition: the v2 header is indented with a comment appended"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_not_contains "$output" "removed v2 (#1711) token snippet" \
        "A header-edited v2 block is not reported removed"
    assert_contains "$output" "still has an older token block ('# setup-gh: GITHUB_TOKEN (v2, #1711; FORGE_TOKEN_EXPORT=true|false|auto) # keep' —" \
        "An indented, commented v2 header is warned about, trimmed and control-char free"
    assert_not_contains "$output" $'\a' "Control characters from the rc never reach the warning"
}

# #1928: the loose match must not fire on the v3 block (even edited) or on a
# lookalike stem that is not word-bounded.
test_v3_and_lookalike_not_warned() {
    printf 'before\n# setup-gh: GITHUB_TOKENS_NOTE\n  # setup-gh: GITHUB_TOKEN (v3, edited)\n' >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "An edited v3 header and a GITHUB_TOKENS lookalike are not warned about"
    command printf 'before\n' >"$TEST_HOME/.bashrc"
    _run_setup_gh_authed >/dev/null || true
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-gh: GITHUB_TOKEN (v3" "Precondition: the v3 block was appended"
    output=$(_run_setup_gh_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "A rerun over the current v3 block warns about nothing"
}

run_test_with_setup test_legacy_header_trailing_space_warned "#1928: trailing-whitespace pre-#1711 header is warned about"
run_test_with_setup test_v2_header_appended_comment_warned "#1928: indented, commented v2 header is warned about"
run_test_with_setup test_v3_and_lookalike_not_warned "#1928: v3 header and lookalike stem do not warn"

# #1928: an over-long edited header is quoted capped at 120 chars, and a v3
# lookalike with more digits ("(v30)") is not mistaken for the v3 block.
test_long_and_v30_headers_warned() {
    local long
    long="# setup-gh: GITHUB_TOKEN # $(command printf 'x%.0s' {1..200})"
    command printf 'before\n%s\n# setup-gh: GITHUB_TOKEN (v30)\n' "$long" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_contains "$output" "older token block ('${long:0:117}...' —" \
        "An over-long header is quoted truncated to 117 chars plus an ellipsis"
    assert_not_contains "$output" "${long:0:118}" \
        "No more than 117 chars of the over-long header reach the warning"
    assert_contains "$output" "older token block ('# setup-gh: GITHUB_TOKEN (v30)' —" \
        "A (v30) header is not treated as the v3 block"
    # The append check shares the warning's v3 predicate: a (v30) header must
    # not suppress the real block, or the rc would carry no v3 block at all.
    assert_file_contains "$TEST_HOME/.bashrc" "# setup-gh: GITHUB_TOKEN (v3, #1893" \
        "The real v3 block is still appended beside a (v30) header"
}

# #1928: the cap boundary — exactly 120 chars is quoted whole, 121 truncates.
test_header_cap_boundary() {
    local at over pad
    pad=$(command printf 'x%.0s' {1..200})
    at="# setup-gh: GITHUB_TOKEN # $pad"
    at="${at:0:120}"
    over="${at}y"
    command printf 'before\n%s\n' "$at" >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_contains "$output" "older token block ('${at}' —" \
        "A 120-char header is quoted whole, with no ellipsis"
    command printf 'before\n%s\n' "$over" >"$TEST_HOME/.bashrc"
    output=$(_run_setup_gh_authed) || true
    assert_contains "$output" "older token block ('${over:0:117}...' —" \
        "A 121-char header is truncated to 117 chars plus an ellipsis"
}

run_test_with_setup test_long_and_v30_headers_warned "#1928: over-long header is capped; (v30) is not v3"
run_test_with_setup test_header_cap_boundary "#1928: leftover-header quote cap boundary (120 whole, 121 truncated)"

# #1928: punctuation right after the stem still marks a header (the stem ends
# at a non-identifier char), and a bare "(v3" header is the v3 block — not
# warned about, and no duplicate v3 block appended.
test_punctuated_and_bare_v3_headers() {
    command printf 'before\n# setup-gh: GITHUB_TOKEN(v2, edited)\n# setup-gh: GITHUB_TOKEN:\n' >"$TEST_HOME/.bashrc"
    local output
    output=$(_run_setup_gh_authed) || true
    assert_contains "$output" "older token block ('# setup-gh: GITHUB_TOKEN(v2, edited)' —" \
        "A header with no space before its suffix is warned about"
    assert_contains "$output" "older token block ('# setup-gh: GITHUB_TOKEN:' —" \
        "A header with punctuation right after the stem is warned about"
    command printf 'before\n# setup-gh: GITHUB_TOKEN (v3\n' >"$TEST_HOME/.bashrc"
    output=$(_run_setup_gh_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "A header ending at (v3 is the current block, not a leftover"
    assert_equals "1" "$(command grep -c '# setup-gh: GITHUB_TOKEN' "$TEST_HOME/.bashrc")" \
        "No duplicate v3 block is appended beside a bare (v3 header"
    command printf 'before\n# setup-gh: GITHUB_TOKEN(v3, unspaced)\n' >"$TEST_HOME/.bashrc"
    output=$(_run_setup_gh_authed) || true
    assert_not_contains "$output" "still has an older token block" \
        "An unspaced (v3 header is the current block, not a leftover"
    assert_equals "1" "$(command grep -c '# setup-gh: GITHUB_TOKEN' "$TEST_HOME/.bashrc")" \
        "No duplicate v3 block is appended beside an unspaced (v3 header"
}

run_test_with_setup test_punctuated_and_bare_v3_headers "#1928: punctuated headers warn; bare (v3 is v3"

generate_report
