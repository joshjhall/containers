#!/usr/bin/env bash
# Behavioural tests for the HTTP-MCP header helpers and the forge auto-detect
# entry point in claude-mcp-lib.sh (split out of claude-setup in #1894).
#
# The older suites (test_mcp_http_auth.sh, test_mcp_user_and_autodetect.sh)
# grep the lib for substrings; these source it and drive the real functions
# against a scratch $HOME, so a moved-but-broken body cannot pass on a comment.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "claude-mcp-lib behaviour (#1894)"

MCP_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-mcp-lib.sh"

setup() {
    TEST_TEMP_DIR="$TEST_SCRATCH_BASE/mcp-lib-$$-$RANDOM"
    command mkdir -p "$TEST_TEMP_DIR/home"
}

teardown() {
    command rm -rf "${TEST_TEMP_DIR:-}" 2>/dev/null || true
}

run_test_with_setup() {
    setup
    run_test "$1" "$2"
    teardown
}

# Run a snippet with the lib sourced, HOME on scratch, and a clean env.
# Extra NAME=VALUE pairs before `--` are passed through; the rest is the snippet.
_in_lib() {
    local -a envs=()
    while [ "$1" != "--" ]; do
        envs+=("$1")
        shift
    done
    shift
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR/home" PATH=/usr/bin:/bin \
        "${envs[@]}" bash -c '. "$1"; shift; eval "$1"' _ "$MCP_LIB" "$1"
}

_config() {
    command cat "$TEST_TEMP_DIR/home/.claude.json"
}

# The header must be the literal ${ANTHROPIC_AUTH_TOKEN} reference: Claude Code
# expands it at request time. Writing the value would persist the token to disk.
test_auth_header_writes_reference_not_token() {
    _in_lib ANTHROPIC_AUTH_TOKEN=sk-secret-1894 -- 'inject_mcp_auth_header srv' >/dev/null
    local auth
    auth=$(command jq -r '.mcpServers.srv.headers.Authorization' "$TEST_TEMP_DIR/home/.claude.json")
    # shellcheck disable=SC2016  # literal reference is the expected value
    assert_equals 'Bearer ${ANTHROPIC_AUTH_TOKEN}' "$auth" "Authorization is the env-var reference"
    assert_not_contains "$(_config)" "sk-secret-1894" "Token value never written to ~/.claude.json"
}

test_auth_header_keeps_existing() {
    printf '%s\n' '{"mcpServers":{"srv":{"headers":{"Authorization":"Bearer custom"}}}}' \
        >"$TEST_TEMP_DIR/home/.claude.json"
    _in_lib -- 'inject_mcp_auth_header srv' >/dev/null
    assert_equals "Bearer custom" \
        "$(command jq -r '.mcpServers.srv.headers.Authorization' "$TEST_TEMP_DIR/home/.claude.json")" \
        "An explicit Authorization header is not overwritten"
}

# Pipe-delimited pairs; split on the FIRST colon only so values keep theirs.
test_inject_headers_parses_pipe_list() {
    _in_lib -- 'inject_mcp_headers srv "X-Api-Key: abc | X-Url: https://h:8443/p"' >/dev/null
    assert_equals "abc" "$(command jq -r '.mcpServers.srv.headers["X-Api-Key"]' "$TEST_TEMP_DIR/home/.claude.json")" \
        "First header injected and trimmed"
    assert_equals "https://h:8443/p" "$(command jq -r '.mcpServers.srv.headers["X-Url"]' "$TEST_TEMP_DIR/home/.claude.json")" \
        "Value containing colons is preserved"
}

test_inject_headers_empty_is_noop() {
    _in_lib -- 'inject_mcp_headers srv ""' >/dev/null
    assert_file_not_exists "$TEST_TEMP_DIR/home/.claude.json" "Empty header string creates no config"
}

# Opt-out must return before scanning /workspace or adding any forge MCP.
test_autodetect_opt_out() {
    local out
    out=$(_in_lib CLAUDE_AUTO_DETECT_MCPS=false MCP_REGISTRY="$PROJECT_ROOT/lib/features/lib/claude/mcp-registry.sh" -- \
        '_add_detected_forge_mcps() { echo ADDED; }; autodetect_forge_mcps; echo "rc=$?"')
    assert_equals "rc=0" "$out" "CLAUDE_AUTO_DETECT_MCPS=false skips detection entirely"
}

test_autodetect_missing_registry() {
    local out
    out=$(_in_lib MCP_REGISTRY="$TEST_TEMP_DIR/no-registry.sh" -- \
        '_add_detected_forge_mcps() { echo ADDED; }; autodetect_forge_mcps; echo "rc=$?"')
    assert_equals "rc=0" "$out" "A missing MCP registry skips detection entirely"
}

run_test_with_setup test_auth_header_writes_reference_not_token "Auth header writes the env-var reference, never the token"
run_test_with_setup test_auth_header_keeps_existing "Auth header leaves an explicit Authorization alone"
run_test_with_setup test_inject_headers_parses_pipe_list "Header injection parses pipe-delimited pairs"
run_test_with_setup test_inject_headers_empty_is_noop "Empty header string is a no-op"
run_test_with_setup test_autodetect_opt_out "Forge auto-detect honours CLAUDE_AUTO_DETECT_MCPS=false"
run_test_with_setup test_autodetect_missing_registry "Forge auto-detect skips when the registry is missing"

generate_report
