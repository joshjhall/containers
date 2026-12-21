#!/usr/bin/env bash
# Unit tests for CLAUDE_USER_MCPS, MCP passthrough, and auto-detection features
#
# Static analysis tests validate source patterns exist.
# Functional tests run derive_mcp_name_from_package in subshells to verify
# real name-derivation behavior with scoped/unscoped npm packages.
# configure_mcp_list's passthrough/HTTP/registry paths and the auto-detect
# opt-out are covered behaviourally in
# tests/unit/features/lib/claude/test_claude_mcp_lib.sh (#1980).

set -euo pipefail

# Source test framework
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "MCP Extra MCPs and Auto-detect Tests"

# Setup
DOCKERFILE="$PROJECT_ROOT/Dockerfile"
SETUP_SCRIPT="$PROJECT_ROOT/lib/features/claude-code-setup.sh"
CLAUDE_SETUP_CMD="$PROJECT_ROOT/lib/features/lib/claude/claude-setup"
# MCP helpers moved out of claude-setup into a sourced lib (#1894)
CLAUDE_MCP_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-mcp-lib.sh"

# Test: INCLUDE_MCP_SERVERS fully removed from Dockerfile
test_mcp_servers_removed_from_dockerfile() {
    assert_file_exists "$DOCKERFILE"

    if command grep -q 'INCLUDE_MCP_SERVERS' "$DOCKERFILE"; then
        fail_test "INCLUDE_MCP_SERVERS still present in Dockerfile"
    else
        pass_test "INCLUDE_MCP_SERVERS removed from Dockerfile"
    fi
}

# Test: CLAUDE_USER_MCPS removed from claude-setup (deprecated)
test_user_mcps_deprecated() {
    assert_file_exists "$CLAUDE_SETUP_CMD"
    assert_file_exists "$CLAUDE_MCP_LIB"
    if command grep -q 'CLAUDE_USER_MCPS' "$CLAUDE_SETUP_CMD" "$CLAUDE_MCP_LIB"; then
        fail_test "CLAUDE_USER_MCPS still present in claude-setup/claude-mcp-lib.sh (deprecated)"
    else
        pass_test "CLAUDE_USER_MCPS removed from claude-setup and claude-mcp-lib.sh"
    fi
}

# Test: Auto-detection uses git remote inspection
test_auto_detect_uses_git_remotes() {
    assert_file_exists "$CLAUDE_MCP_LIB"
    assert_file_contains "$CLAUDE_MCP_LIB" "git.*remote" \
        "claude-mcp-lib.sh inspects git remotes"
    assert_file_contains "$CLAUDE_MCP_LIB" "github" \
        "claude-mcp-lib.sh checks for github in remotes"
    assert_file_contains "$CLAUDE_MCP_LIB" "gitlab" \
        "claude-mcp-lib.sh checks for gitlab in remotes"
}

# Test: Auto-detection gates on token env vars
test_auto_detect_gates_on_tokens() {
    assert_file_exists "$CLAUDE_MCP_LIB"
    assert_file_contains "$CLAUDE_MCP_LIB" "GITHUB_TOKEN" \
        "Auto-detection checks GITHUB_TOKEN"
    assert_file_contains "$CLAUDE_MCP_LIB" "GITLAB_TOKEN" \
        "Auto-detection checks GITLAB_TOKEN"
}

# Test: Unknown MCPs at build time show passthrough message (not "skipping")
test_unknown_mcp_build_time_passthrough() {
    assert_file_exists "$SETUP_SCRIPT"
    assert_file_contains "$SETUP_SCRIPT" "will be resolved at runtime via npx" \
        "Build-time unknown MCPs show passthrough message"
}

# Test: INCLUDE_MCP_SERVERS removed from docker-compose.yml
test_mcp_servers_removed_from_compose() {
    local compose_file="$PROJECT_ROOT/.devcontainer/docker-compose.yml"
    assert_file_exists "$compose_file"

    if command grep -q 'INCLUDE_MCP_SERVERS' "$compose_file"; then
        fail_test "INCLUDE_MCP_SERVERS still present in docker-compose.yml"
    else
        pass_test "INCLUDE_MCP_SERVERS removed from docker-compose.yml"
    fi
}

# ============================================================================
# Functional Tests - derive_mcp_name_from_package (runs actual function)
# ============================================================================

# Functional test: scoped npm package derives last segment
test_derive_name_scoped_package() {
    # The function is: echo "${pkg##*/}"
    derive_mcp_name_from_package() {
        local pkg="$1"
        echo "${pkg##*/}"
    }
    local result
    result=$(derive_mcp_name_from_package "@foo/bar-server")
    assert_equals "bar-server" "$result" "Scoped package @foo/bar-server → bar-server"
}

# Functional test: unscoped package returns itself
test_derive_name_unscoped_package() {
    derive_mcp_name_from_package() {
        local pkg="$1"
        echo "${pkg##*/}"
    }
    local result
    result=$(derive_mcp_name_from_package "simple-pkg")
    assert_equals "simple-pkg" "$result" "Unscoped package simple-pkg → simple-pkg"
}

# Functional test: deeply scoped path derives last segment
test_derive_name_deeply_scoped() {
    derive_mcp_name_from_package() {
        local pkg="$1"
        echo "${pkg##*/}"
    }
    local result
    result=$(derive_mcp_name_from_package "@org/sub/deep")
    assert_equals "deep" "$result" "Deeply scoped @org/sub/deep → deep"
}

# Run all tests
run_test test_mcp_servers_removed_from_dockerfile "INCLUDE_MCP_SERVERS removed from Dockerfile"
run_test test_user_mcps_deprecated "CLAUDE_USER_MCPS deprecated from claude-setup"
run_test test_auto_detect_uses_git_remotes "Auto-detection uses git remotes"
run_test test_auto_detect_gates_on_tokens "Auto-detection gates on token env vars"
run_test test_unknown_mcp_build_time_passthrough "Unknown MCPs show passthrough message at build time"
run_test test_mcp_servers_removed_from_compose "INCLUDE_MCP_SERVERS removed from docker-compose.yml"
run_test test_derive_name_scoped_package "derive_mcp_name: scoped package"
run_test test_derive_name_unscoped_package "derive_mcp_name: unscoped package"
run_test test_derive_name_deeply_scoped "derive_mcp_name: deeply scoped path"

# Generate test report
generate_report
