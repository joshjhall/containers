#!/usr/bin/env bash
# Unit tests for MCP server registry
#
# This test validates that:
# 1. All registered MCP servers return valid npm packages
# 2. All registered MCP servers return valid add_args
# 3. Unknown server names are rejected
# 4. The registry list function returns all servers

set -euo pipefail

# Source test framework
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "MCP Server Registry Tests"

# Setup
REGISTRY_FILE="$PROJECT_ROOT/lib/features/lib/claude/mcp-registry.sh"

# Test: Registry file exists and is executable
test_registry_file_exists() {
    assert_file_exists "$REGISTRY_FILE"
    assert_executable "$REGISTRY_FILE"
}

# Test: All npm/uvx servers return packages; local-binary servers do not
test_npm_packages() {
    source "$REGISTRY_FILE"

    local servers
    servers=$(mcp_registry_list)

    for server in $servers; do
        local pkg_type
        pkg_type=$(mcp_registry_get_package_type "$server")
        if [ "$pkg_type" = "local" ]; then
            # Local binaries have no npm package — get_npm_package returns non-zero.
            if mcp_registry_get_npm_package "$server" >/dev/null 2>&1; then
                fail_test "$server is local type but returned an npm package"
            else
                pass_test "$server (local) has no npm package"
            fi
        else
            local package
            package=$(mcp_registry_get_npm_package "$server")
            assert_true [ -n "$package" ] "$server has npm package"
        fi
    done
}

# Test: Specific npm package mappings
test_npm_package_values() {
    source "$REGISTRY_FILE"

    local package
    package=$(mcp_registry_get_npm_package "brave-search")
    assert_equals "@modelcontextprotocol/server-brave-search" "$package" "brave-search npm package"

    package=$(mcp_registry_get_npm_package "fetch")
    assert_equals "@modelcontextprotocol/server-fetch" "$package" "fetch npm package"

    package=$(mcp_registry_get_npm_package "memory")
    assert_equals "@modelcontextprotocol/server-memory" "$package" "memory npm package"

    package=$(mcp_registry_get_npm_package "sequential-thinking")
    assert_equals "@modelcontextprotocol/server-sequential-thinking" "$package" "sequential-thinking npm package"

    package=$(mcp_registry_get_npm_package "git")
    assert_equals "@modelcontextprotocol/server-git" "$package" "git npm package"

    package=$(mcp_registry_get_npm_package "github")
    assert_equals "@modelcontextprotocol/server-github" "$package" "github npm package"

    package=$(mcp_registry_get_npm_package "gitlab")
    assert_equals "@modelcontextprotocol/server-gitlab" "$package" "gitlab npm package"

    package=$(mcp_registry_get_npm_package "sentry")
    assert_equals "@sentry/mcp-server" "$package" "sentry npm package"

    package=$(mcp_registry_get_npm_package "perplexity")
    assert_equals "@perplexity-ai/mcp-server" "$package" "perplexity npm package"

    package=$(mcp_registry_get_npm_package "kagi")
    assert_equals "kagimcp" "$package" "kagi package"
}

# Test: All registered servers return add args with correct structure
test_add_args() {
    source "$REGISTRY_FILE"

    local servers
    servers=$(mcp_registry_list)

    for server in $servers; do
        local args
        args=$(mcp_registry_get_add_args "$server")
        assert_not_empty "$args" "$server has add args"
        # All args should contain -t stdio
        assert_contains "$args" "-t stdio" "$server args include -t stdio"
        # Args should contain the appropriate runner: npx -y (npm), uvx
        # (Python), or a direct binary path (local).
        local pkg_type
        pkg_type=$(mcp_registry_get_package_type "$server")
        case "$pkg_type" in
            uvx)
                assert_contains "$args" "uvx" "$server args include uvx"
                ;;
            local)
                # No package runner — invokes the installed binary directly.
                assert_contains "$args" "/usr/local/bin/" "$server (local) args invoke a binary path"
                ;;
            *)
                assert_contains "$args" "npx -y" "$server args include npx -y"
                ;;
        esac
    done
}

# Test: Credentialed servers inject their secret at point of use (#1870):
# the command is wrapped in with-op-secrets and no `-e 'VAR=${VAR}'` remains
# (that form needed the secret exported in claude's env — the leak).
test_env_vars_in_args() {
    source "$REGISTRY_FILE"

    local W="/usr/local/bin/with-op-secrets" server spec args
    for pair in brave-search:BRAVE_API_KEY sentry:SENTRY_ACCESS_TOKEN \
        perplexity:PERPLEXITY_API_KEY kagi:KAGI_API_KEY \
        github:GITHUB_PERSONAL_ACCESS_TOKEN=GITHUB_TOKEN \
        gitlab:GITLAB_PERSONAL_ACCESS_TOKEN=GITLAB_TOKEN; do
        server="${pair%%:*}"
        spec="${pair#*:}"
        args=$(mcp_registry_get_add_args "$server")
        assert_contains "$args" "-t stdio $server -- $W $spec -- " \
            "$server wraps its command with with-op-secrets $spec"
        assert_not_contains "$args" "-e " "$server no longer passes -e \${VAR}"
        assert_not_contains "$args" '${' "$server has no env-var expansion left"
    done
}

# Test: the args split into the exact argv claude-setup hands to
# `claude mcp add` (it evals them into an array).
test_wrapped_args_split() {
    source "$REGISTRY_FILE"

    local args add_args_array
    args=$(mcp_registry_get_add_args "kagi")
    eval "add_args_array=($args)"
    assert_equals "-t|stdio|kagi|--|/usr/local/bin/with-op-secrets|KAGI_API_KEY|--|uvx|--python|3.13|kagimcp" \
        "$(
            IFS='|'
            printf '%s' "${add_args_array[*]}"
        )" \
        "kagi args split into the expected argv"
}

# Test: pre-#1870 configs are detected for migration; current ones, and
# servers whose wanted args don't use the wrapper (custom/uncredentialed), are not.
test_entry_is_stale() {
    source "$REGISTRY_FILE"

    local kagi_args fetch_args
    kagi_args=$(mcp_registry_get_add_args kagi)
    fetch_args=$(mcp_registry_get_add_args fetch)
    if mcp_registry_entry_is_stale "$kagi_args" "kagi: uvx --python 3.13 kagimcp - ✓ Connected"; then
        pass_test "unwrapped kagi config is stale"
    else
        fail_test "unwrapped kagi config should be stale"
    fi
    if mcp_registry_entry_is_stale "$kagi_args" "kagi: /usr/local/bin/with-op-secrets KAGI_API_KEY -- uvx --python 3.13 kagimcp - ✓ Connected"; then
        fail_test "wrapped kagi config should not be stale"
    else
        pass_test "wrapped kagi config is current"
    fi
    if mcp_registry_entry_is_stale "$fetch_args" "fetch: npx -y @modelcontextprotocol/server-fetch - ✓ Connected"; then
        fail_test "uncredentialed entry should never be stale"
    else
        pass_test "uncredentialed entry is never stale"
    fi
    if mcp_registry_entry_is_stale "-t stdio kagi -- /opt/my-kagi" "kagi: /opt/my-kagi - ✓ Connected"; then
        fail_test "custom server reusing a registry name should not be stale"
    else
        pass_test "custom server reusing a registry name is left alone"
    fi
    # The real migration path: claude-setup passes the REGISTRY args while the
    # user has their own same-named server configured — it must not be churned.
    if mcp_registry_entry_is_stale "$kagi_args" "kagi: /opt/my-kagi --token-file /x - ✓ Connected"; then
        fail_test "user's custom same-named server should not be stale against registry args"
    else
        pass_test "user's custom same-named server is not stale against registry args"
    fi
    if mcp_registry_entry_is_stale "$kagi_args" "kagi: uvx --python 3.13 kagimcp --my-flag - ✓ Connected"; then
        fail_test "customised registry command (extra flag) should not be stale"
    else
        pass_test "customised registry command (extra flag) is left alone"
    fi
    local github_args
    github_args=$(mcp_registry_get_add_args github)
    if mcp_registry_entry_is_stale "$github_args" "github: npx -y @modelcontextprotocol/server-github - ✓ Connected"; then
        pass_test "unwrapped registry github config is stale"
    else
        fail_test "unwrapped registry github config should be stale"
    fi
    if mcp_registry_entry_is_stale "$github_args" "github: https://api.githubcopilot.com/mcp/ (HTTP) - ✓ Connected"; then
        fail_test "user's HTTP github server should not be stale"
    else
        pass_test "user's HTTP github server is left alone"
    fi
    if mcp_registry_entry_is_stale "with-op-secrets X" "x: some-cmd - ✓ Connected"; then
        fail_test "wrapped args without a -- separator should not be stale"
    else
        pass_test "wrapped args without a -- separator are not stale"
    fi
    if mcp_registry_entry_is_stale "$kagi_args" ""; then
        fail_test "empty configured line should not be stale"
    else
        pass_test "empty configured line is not stale"
    fi
}

# Test: Servers without required env vars have clean args
test_no_env_vars_when_not_needed() {
    source "$REGISTRY_FILE"

    local args
    args=$(mcp_registry_get_add_args "fetch")
    assert_not_contains "$args" "-e " "fetch args have no env vars"

    args=$(mcp_registry_get_add_args "sequential-thinking")
    assert_not_contains "$args" "-e " "sequential-thinking args have no env vars"

    args=$(mcp_registry_get_add_args "git")
    assert_not_contains "$args" "-e " "git args have no env vars"
}

# Test: env_docs returns correct values
test_env_docs() {
    source "$REGISTRY_FILE"

    local docs
    docs=$(mcp_registry_get_env_docs "brave-search")
    assert_equals "BRAVE_API_KEY" "$docs" "brave-search env docs"

    docs=$(mcp_registry_get_env_docs "sentry")
    assert_equals "SENTRY_ACCESS_TOKEN" "$docs" "sentry env docs"

    docs=$(mcp_registry_get_env_docs "fetch")
    assert_equals "" "$docs" "fetch has no required env vars"

    docs=$(mcp_registry_get_env_docs "sequential-thinking")
    assert_equals "" "$docs" "sequential-thinking has no required env vars"

    docs=$(mcp_registry_get_env_docs "kagi")
    assert_equals "KAGI_API_KEY" "$docs" "kagi env docs"

    docs=$(mcp_registry_get_env_docs "github")
    assert_equals "GITHUB_TOKEN" "$docs" "github env docs"
}

# Test: Unknown server name returns error
test_unknown_server_rejected() {
    source "$REGISTRY_FILE"

    if mcp_registry_get_npm_package "nonexistent-server" >/dev/null 2>&1; then
        fail_test "Unknown server should return error from get_npm_package"
    else
        pass_test "Unknown server rejected by get_npm_package"
    fi

    if mcp_registry_get_add_args "nonexistent-server" >/dev/null 2>&1; then
        fail_test "Unknown server should return error from get_add_args"
    else
        pass_test "Unknown server rejected by get_add_args"
    fi
}

# Test: is_registered correctly identifies servers
test_is_registered() {
    source "$REGISTRY_FILE"

    assert_true mcp_registry_is_registered "brave-search" "brave-search is registered"
    assert_true mcp_registry_is_registered "fetch" "fetch is registered"
    assert_true mcp_registry_is_registered "memory" "memory is registered"
    assert_true mcp_registry_is_registered "git" "git is registered"
    assert_true mcp_registry_is_registered "github" "github is registered"
    assert_true mcp_registry_is_registered "gitlab" "gitlab is registered"
    assert_true mcp_registry_is_registered "sentry" "sentry is registered"
    assert_true mcp_registry_is_registered "kagi" "kagi is registered"
    assert_true mcp_registry_is_registered "codegraph" "codegraph (local) is registered"

    assert_false mcp_registry_is_registered "nonexistent" "nonexistent is not registered"
    assert_false mcp_registry_is_registered "" "empty string is not registered"
}

# Test: list function returns all servers
test_list_function() {
    source "$REGISTRY_FILE"

    local list
    list=$(mcp_registry_list)

    assert_contains "$list" "brave-search" "list includes brave-search"
    assert_contains "$list" "fetch" "list includes fetch"
    assert_contains "$list" "memory" "list includes memory"
    assert_contains "$list" "sequential-thinking" "list includes sequential-thinking"
    assert_contains "$list" "git" "list includes git"
    assert_contains "$list" "github" "list includes github"
    assert_contains "$list" "gitlab" "list includes gitlab"
    assert_contains "$list" "sentry" "list includes sentry"
    assert_contains "$list" "perplexity" "list includes perplexity"
    assert_contains "$list" "kagi" "list includes kagi"
    assert_contains "$list" "codegraph" "list includes codegraph"
}

# Test: Package type returns correct values
test_package_type() {
    source "$REGISTRY_FILE"

    local pkg_type
    pkg_type=$(mcp_registry_get_package_type "brave-search")
    assert_equals "npm" "$pkg_type" "brave-search is npm type"

    pkg_type=$(mcp_registry_get_package_type "fetch")
    assert_equals "npm" "$pkg_type" "fetch is npm type"

    pkg_type=$(mcp_registry_get_package_type "github")
    assert_equals "npm" "$pkg_type" "github is npm type"

    pkg_type=$(mcp_registry_get_package_type "gitlab")
    assert_equals "npm" "$pkg_type" "gitlab is npm type"

    pkg_type=$(mcp_registry_get_package_type "kagi")
    assert_equals "uvx" "$pkg_type" "kagi is uvx type"

    pkg_type=$(mcp_registry_get_package_type "codegraph")
    assert_equals "local" "$pkg_type" "codegraph is local type"

    if mcp_registry_get_package_type "nonexistent" >/dev/null 2>&1; then
        fail_test "Unknown server should return error from get_package_type"
    else
        pass_test "Unknown server rejected by get_package_type"
    fi
}

# Test: codegraph local-binary entry is fully and correctly wired
test_local_binary_codegraph() {
    source "$REGISTRY_FILE"

    local pkg_type
    pkg_type=$(mcp_registry_get_package_type "codegraph")
    assert_equals "local" "$pkg_type" "codegraph package type is local"

    assert_true mcp_registry_is_registered "codegraph" "codegraph is registered"

    # Local binaries have no npm package.
    if mcp_registry_get_npm_package "codegraph" >/dev/null 2>&1; then
        fail_test "codegraph should not return an npm package"
    else
        pass_test "codegraph has no npm package"
    fi

    local args
    args=$(mcp_registry_get_add_args "codegraph")
    assert_contains "$args" "-t stdio" "codegraph args include -t stdio"
    assert_contains "$args" "/usr/local/bin/codegraph" "codegraph args invoke the installed binary"
    assert_contains "$args" "serve --mcp" "codegraph args include serve --mcp"
    assert_not_contains "$args" "npx" "codegraph args do not use npx"
    assert_not_contains "$args" "uvx" "codegraph args do not use uvx"

    local docs
    docs=$(mcp_registry_get_env_docs "codegraph")
    assert_equals "" "$docs" "codegraph requires no env vars"
}

# Test: Registry is referenced in claude-code-setup.sh, claude-setup, and the
# MCP library claude-setup sources (#1894)
test_registry_used_in_setup() {
    local setup_file="$PROJECT_ROOT/lib/features/claude-code-setup.sh"
    local claude_setup_cmd="$PROJECT_ROOT/lib/features/lib/claude/claude-setup"
    local mcp_lib="$PROJECT_ROOT/lib/features/lib/claude/claude-mcp-lib.sh"
    assert_file_exists "$setup_file"
    assert_file_exists "$claude_setup_cmd"
    assert_file_contains "$setup_file" "mcp-registry.sh" "claude-code-setup.sh references mcp-registry.sh"
    assert_file_contains "$setup_file" "mcp_registry_is_registered" "claude-code-setup.sh uses registry validation"
    assert_file_contains "$claude_setup_cmd" 'MCP_REGISTRY="/etc/container/config/mcp-registry.sh"' \
        "claude-setup points the MCP library at the runtime registry"
    assert_file_contains "$mcp_lib" "mcp_registry_get_add_args" "claude-mcp-lib uses registry add args"
}

# Run all tests
run_test test_registry_file_exists "Registry file exists and is executable"
run_test test_npm_packages "All registered servers return npm packages"
run_test test_npm_package_values "Specific npm package mappings are correct"
run_test test_add_args "All registered servers return add args with correct structure"
run_test test_env_vars_in_args "Credentialed servers wrap their command with with-op-secrets (#1870)"
run_test test_wrapped_args_split "Wrapped args split into the expected argv"
run_test test_entry_is_stale "Pre-#1870 configs are detected as stale"
run_test test_no_env_vars_when_not_needed "Servers without env vars have clean args"
run_test test_env_docs "Environment docs return correct values"
run_test test_unknown_server_rejected "Unknown server names are rejected"
run_test test_is_registered "is_registered correctly identifies servers"
run_test test_list_function "List function returns all servers"
run_test test_package_type "Package type returns correct values"
run_test test_local_binary_codegraph "codegraph local-binary entry is correctly wired"
run_test test_registry_used_in_setup "Registry is referenced in claude-code-setup.sh"

# Generate test report
generate_report
