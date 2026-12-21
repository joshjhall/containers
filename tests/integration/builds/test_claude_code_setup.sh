#!/usr/bin/env bash
# @tier: weekly
# @ci: scheduled — builds six purpose-specific images (incl. RUST_DEV) of its own (#1027)
# Test Claude Code setup (CLI, MCP servers, and plugin integrations)
#
# This test verifies the Claude Code setup installed by claude-code-setup.sh:
# - Claude Code CLI installation
# - MCP servers: filesystem, github, gitlab (npm packages)
# - bash-language-server (npm package)
# - claude-setup command for plugin/MCP configuration
# - Build-time config file for runtime plugin installation
#
# Note: claude-code-setup.sh runs after dev-tools.sh and reads enabled-features.conf

# Get the directory where this script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source the test framework
source "$SCRIPT_DIR/../../framework.sh"

# Initialize the test framework
init_test_framework

# This suite builds and runs containers (#831).
require_docker

# For standalone testing, we build from containers directory
export BUILD_CONTEXT="$CONTAINERS_DIR"

# Define test suite
test_suite "Claude Code Setup (CLI, MCP, Plugins)"

# Test: Claude Code setup with dev-tools + Node.js
test_claude_code_setup_with_node() {
    local image="test-claude-code-setup-$$"
    echo "Building image with INCLUDE_DEV_TOOLS=true and INCLUDE_NODE=true"

    # Build with dev-tools and Node.js (no INCLUDE_MCP_SERVERS needed)
    assert_build_succeeds "Dockerfile" \
        --build-arg PROJECT_PATH=. \
        --build-arg PROJECT_NAME=test-claude-code-setup \
        --build-arg INCLUDE_DEV_TOOLS=true \
        --build-arg INCLUDE_NODE=true \
        -t "$image"

    # Verify Node.js is installed
    assert_executable_in_path "$image" "node"
    assert_executable_in_path "$image" "npm"

    # Verify core MCP server is installed globally (check /usr/local where build installs them)
    # Note: GitHub/GitLab MCPs are now optional via CLAUDE_EXTRA_MCPS
    assert_command_in_container "$image" \
        "test -d /usr/local/lib/node_modules/@modelcontextprotocol/server-filesystem && echo 'installed'" \
        "installed"

    # Verify bash-language-server is installed
    assert_command_in_container "$image" \
        "test -d /usr/local/lib/node_modules/bash-language-server && echo 'installed'" \
        "installed"
}

# Test: claude-setup command exists and is executable
test_claude_setup_command() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify claude-setup command exists
    assert_executable_in_path "$image" "claude-setup"

    # Verify it has correct permissions
    assert_command_in_container "$image" \
        "test -x /usr/local/bin/claude-setup && echo 'executable'" \
        "executable"
}

# Test: Correct marketplace used in claude-setup script
test_correct_marketplace() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify claude-setup uses correct marketplace (claude-plugins-official)
    assert_command_in_container "$image" \
        "grep -q 'claude-plugins-official' /usr/local/bin/claude-setup && echo 'correct'" \
        "correct"

    # Verify old marketplace (Piebald-AI) is NOT used
    assert_command_in_container "$image" \
        "grep -q 'Piebald-AI' /usr/local/bin/claude-setup && echo 'old' || echo 'good'" \
        "good"
}

# Test: Correct plugin names in claude-setup script
test_plugin_names() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify correct LSP plugin names are used
    assert_command_in_container "$image" \
        "grep -q 'rust-analyzer-lsp' /usr/local/bin/claude-setup && echo 'correct'" \
        "correct"

    assert_command_in_container "$image" \
        "grep -q 'pyright-lsp' /usr/local/bin/claude-setup && echo 'correct'" \
        "correct"

    assert_command_in_container "$image" \
        "grep -q 'typescript-lsp' /usr/local/bin/claude-setup && echo 'correct'" \
        "correct"

    assert_command_in_container "$image" \
        "grep -q 'kotlin-lsp' /usr/local/bin/claude-setup && echo 'correct'" \
        "correct"

    # Verify core plugins are listed (figma moved to optional, available via CLAUDE_EXTRA_PLUGINS)
    assert_command_in_container "$image" \
        "grep -q 'install_plugin \"commit-commands\"' /usr/local/bin/claude-setup && echo 'has commit-commands'" \
        "has commit-commands"

    assert_command_in_container "$image" \
        "grep -q 'install_plugin \"pr-review-toolkit\"' /usr/local/bin/claude-setup && echo 'has pr-review'" \
        "has pr-review"
}

# Test: Build-time config file created with correct flags
test_enabled_features_config() {
    local image="test-claude-config-$$"

    # Build with specific features enabled
    assert_build_succeeds "Dockerfile" \
        --build-arg PROJECT_PATH=. \
        --build-arg PROJECT_NAME=test \
        --build-arg INCLUDE_DEV_TOOLS=true \
        --build-arg INCLUDE_NODE=true \
        --build-arg INCLUDE_PYTHON_DEV=true \
        --build-arg INCLUDE_RUST_DEV=true \
        -t "$image"

    # Verify config file exists
    assert_command_in_container "$image" \
        "test -f /etc/container/config/enabled-features.conf && echo 'exists'" \
        "exists"

    # Verify Python flag is set correctly
    assert_command_in_container "$image" \
        "grep 'INCLUDE_PYTHON_DEV=true' /etc/container/config/enabled-features.conf && echo 'python'" \
        "python"

    # Verify Rust flag is set correctly
    assert_command_in_container "$image" \
        "grep 'INCLUDE_RUST_DEV=true' /etc/container/config/enabled-features.conf && echo 'rust'" \
        "rust"

    # Verify Node flag is set (should be false since we used INCLUDE_NODE not INCLUDE_NODE_DEV)
    assert_command_in_container "$image" \
        "grep 'INCLUDE_NODE_DEV=false' /etc/container/config/enabled-features.conf && echo 'node_dev_false'" \
        "node_dev_false"
}

# Test: Figma MCP is configured in claude-setup script
test_figma_mcp() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify figma-desktop MCP is configured
    assert_command_in_container "$image" \
        "grep -q 'figma-desktop' /usr/local/bin/claude-setup && echo 'has figma'" \
        "has figma"

    # Verify Docker host URL is used
    assert_command_in_container "$image" \
        "grep -q 'host.docker.internal:3845' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has docker host'" \
        "has docker host"
}

# Test: Extra MCP servers configured via CLAUDE_EXTRA_MCPS
test_extra_mcp_config() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify claude-setup has CLAUDE_EXTRA_MCPS configuration logic
    assert_command_in_container "$image" \
        "grep -q 'CLAUDE_EXTRA_MCPS' /usr/local/bin/claude-setup && echo 'has extra mcps'" \
        "has extra mcps"

    # Verify MCP registry is used for extra MCP configuration
    assert_command_in_container "$image" \
        "grep -q 'mcp_registry_is_registered' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has registry'" \
        "has registry"
}

# Test: MCP idempotency check
test_mcp_idempotency() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify claude-setup has MCP server existence check
    assert_command_in_container "$image" \
        "grep -q 'has_mcp_server' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'is idempotent'" \
        "is idempotent"
}

# Test: Plugin installation skipped when not authenticated
test_plugin_auth_check() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify claude-setup has authentication check
    assert_command_in_container "$image" \
        "grep -q 'is_claude_authenticated' /usr/local/bin/claude-setup && echo 'has auth check'" \
        "has auth check"

    # Verify claude-setup checks for interactive authentication (not env vars)
    assert_command_in_container "$image" \
        "grep -q 'Run Claude and authenticate' /usr/local/bin/claude-setup && echo 'requires interactive auth'" \
        "requires interactive auth"
}

# Test: Extra MCP servers installed with CLAUDE_EXTRA_MCPS
test_extra_mcps_installed() {
    local image="test-claude-extra-mcps-$$"

    # Build with extra MCPs
    assert_build_succeeds "Dockerfile" \
        --build-arg PROJECT_PATH=. \
        --build-arg PROJECT_NAME=test-claude-extra-mcps \
        --build-arg INCLUDE_DEV_TOOLS=true \
        --build-arg INCLUDE_NODE=true \
        --build-arg CLAUDE_EXTRA_MCPS="fetch,memory" \
        -t "$image"

    # Verify extra MCP npm packages are installed
    assert_command_in_container "$image" \
        "test -d /usr/local/lib/node_modules/@modelcontextprotocol/server-fetch && echo 'installed'" \
        "installed"

    assert_command_in_container "$image" \
        "test -d /usr/local/lib/node_modules/@modelcontextprotocol/server-memory && echo 'installed'" \
        "installed"

    # Verify MCP registry is persisted to runtime config
    assert_command_in_container "$image" \
        "test -f /etc/container/config/mcp-registry.sh && echo 'exists'" \
        "exists"

    # Verify enabled-features.conf contains CLAUDE_EXTRA_MCPS_DEFAULT
    assert_command_in_container "$image" \
        "grep 'CLAUDE_EXTRA_MCPS_DEFAULT' /etc/container/config/enabled-features.conf && echo 'has mcps'" \
        "has mcps"

    # Verify claude-setup has extra MCP configuration logic
    assert_command_in_container "$image" \
        "grep -q 'mcp_registry_is_registered' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has registry'" \
        "has registry"
}

# Test: Unknown MCP server name handled gracefully (no build failure)
test_unknown_mcp_graceful() {
    local image="test-claude-unknown-mcp-$$"

    # Build with an unknown MCP name - should NOT fail
    assert_build_succeeds "Dockerfile" \
        --build-arg PROJECT_PATH=. \
        --build-arg PROJECT_NAME=test-claude-unknown-mcp \
        --build-arg INCLUDE_DEV_TOOLS=true \
        --build-arg INCLUDE_NODE=true \
        --build-arg CLAUDE_EXTRA_MCPS="fetch,nonexistent-server" \
        -t "$image"

    # Verify the valid MCP was still installed despite the invalid one
    assert_command_in_container "$image" \
        "test -d /usr/local/lib/node_modules/@modelcontextprotocol/server-fetch && echo 'installed'" \
        "installed"
}

# Test: MCP not installed without Node.js
test_mcp_requires_node() {
    local image="test-claude-no-node-$$"

    # Build with dev-tools but no Node.js
    assert_build_succeeds "Dockerfile" \
        --build-arg PROJECT_PATH=. \
        --build-arg PROJECT_NAME=test-claude-no-node \
        --build-arg INCLUDE_DEV_TOOLS=true \
        --build-arg INCLUDE_NODE=false \
        -t "$image"

    # Verify MCP servers are NOT installed when Node.js is not available
    assert_command_in_container "$image" \
        "test -d /usr/local/lib/node_modules/@modelcontextprotocol/server-filesystem && echo 'installed' || echo 'not installed'" \
        "not installed"
}

# Test: ANTHROPIC_AUTH_TOKEN detection
test_anthropic_auth_token_detection() {
    local image="test-claude-token-$$"
    echo "Testing ANTHROPIC_AUTH_TOKEN authentication detection..."

    # Build container with DEV_TOOLS
    assert_build_succeeds "Dockerfile" \
        --build-arg PROJECT_PATH=. \
        --build-arg PROJECT_NAME=test \
        --build-arg INCLUDE_DEV_TOOLS=true \
        -t "$image"

    # Test 1: Token auth is detected
    assert_command_in_container "$image" \
        "ANTHROPIC_AUTH_TOKEN=test-token-123 bash -c 'source /usr/local/bin/claude-setup && is_claude_authenticated && echo \"AUTH_DETECTED\"'" \
        "AUTH_DETECTED"

    # Test 2: is_claude_authenticated function exists
    assert_command_in_container "$image" \
        "grep -q 'ANTHROPIC_AUTH_TOKEN' /usr/local/bin/claude-setup && echo 'has token check'" \
        "has token check"
}

# Test: Marketplace availability detection in watcher
test_marketplace_availability_detection() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"
    echo "Testing marketplace availability detection in watcher..."

    # Marketplace check lives in the watcher (not claude-setup)
    assert_command_in_container "$image" \
        "grep -q '_is_marketplace_available' /usr/local/bin/claude-auth-watcher && echo 'FUNCTION_EXISTS'" \
        "FUNCTION_EXISTS"

    # Verify marketplace check uses claude plugin list
    assert_command_in_container "$image" \
        "grep -q 'claude plugin list' /usr/local/bin/claude-auth-watcher && echo 'uses plugin list'" \
        "uses plugin list"
}

# Test: ANTHROPIC_MODEL export
test_anthropic_model_export() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"
    echo "Testing ANTHROPIC_MODEL environment variable export..."

    # Verify bashrc script exists
    assert_command_in_container "$image" \
        "test -f /etc/bashrc.d/95-claude-env.sh && echo 'exists'" \
        "exists"

    # Verify ANTHROPIC_MODEL is handled in the script
    assert_command_in_container "$image" \
        "grep -q 'ANTHROPIC_MODEL' /etc/bashrc.d/95-claude-env.sh && echo 'has model var'" \
        "has model var"

    # Test that ANTHROPIC_MODEL exports correctly
    assert_command_in_container "$image" \
        "ANTHROPIC_MODEL=opus bash -c 'source /etc/bashrc.d/95-claude-env.sh && echo \$ANTHROPIC_MODEL'" \
        "opus"
}

# Test: CLAUDE_CHANNEL default
test_claude_channel_default() {
    local image="test-claude-channel-default-$$"
    echo "Testing CLAUDE_CHANNEL default value..."

    # Build without specifying channel
    BUILD_OUTPUT=$(docker build \
        --build-arg PROJECT_PATH=. \
        --build-arg PROJECT_NAME=test \
        --build-arg INCLUDE_DEV_TOOLS=true \
        -t "$image" \
        "$BUILD_CONTEXT" 2>&1)

    # Check if the build output mentions the correct default channel
    if echo "$BUILD_OUTPUT" | command grep -q "channel: latest"; then
        echo "✓ CLAUDE_CHANNEL defaults to 'latest'"
    else
        # Also check the feature script itself
        assert_command_in_container "$image" \
            "grep 'CLAUDE_CHANNEL=\${CLAUDE_CHANNEL:-latest}' /tmp/build-scripts/features/claude-code-setup.sh || echo 'defaults to latest'" \
            "defaults to latest"
    fi
}

# Test: claude-auth-watcher uses ANTHROPIC_AUTH_TOKEN
test_watcher_token_support() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"
    echo "Testing claude-auth-watcher ANTHROPIC_AUTH_TOKEN support..."

    # Verify watcher script checks for token auth
    assert_command_in_container "$image" \
        "grep -q 'ANTHROPIC_AUTH_TOKEN' /usr/local/bin/claude-auth-watcher && echo 'has token check'" \
        "has token check"
}

# Test: bashrc hook checks for token auth
test_bashrc_hook_token_support() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"
    echo "Testing bashrc hook ANTHROPIC_AUTH_TOKEN support..."

    # Verify bashrc hook checks for token auth
    assert_command_in_container "$image" \
        "grep -q 'ANTHROPIC_AUTH_TOKEN' /etc/bashrc.d/90-claude-auth-check.sh && echo 'has token check'" \
        "has token check"
}

# Test: Watcher resolves OP refs for authentication
test_watcher_op_resolution() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"
    echo "Testing claude-auth-watcher OP ref resolution support..."

    # Verify watcher has OP resolution logic
    assert_command_in_container "$image" \
        "grep -q 'OP_ANTHROPIC_AUTH_TOKEN_REF' /usr/local/bin/claude-auth-watcher && echo 'has op ref check'" \
        "has op ref check"

    # Verify watcher has OP_SERVICE_ACCOUNT_TOKEN check
    assert_command_in_container "$image" \
        "grep -q 'OP_SERVICE_ACCOUNT_TOKEN' /usr/local/bin/claude-auth-watcher && echo 'has sa token check'" \
        "has sa token check"

    # Verify watcher uses op read for resolution
    assert_command_in_container "$image" \
        "grep -q 'op read' /usr/local/bin/claude-auth-watcher && echo 'uses op read'" \
        "uses op read"
}

# Test: claude-setup resolves OP refs for authentication
test_setup_op_resolution() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"
    echo "Testing claude-setup OP ref resolution support..."

    # Verify claude-setup has OP resolution logic
    assert_command_in_container "$image" \
        "grep -q 'OP_ANTHROPIC_AUTH_TOKEN_REF' /usr/local/bin/claude-setup && echo 'has op ref check'" \
        "has op ref check"

    # Verify claude-setup uses op read
    assert_command_in_container "$image" \
        "grep -q 'op read' /usr/local/bin/claude-setup && echo 'uses op read'" \
        "uses op read"
}

# Test: CLAUDE_USER_MCPS removed from claude-setup (deprecated)
test_user_mcps_deprecated() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify CLAUDE_USER_MCPS is NOT in claude-setup
    assert_command_in_container "$image" \
        "! grep -q 'CLAUDE_USER_MCPS' /usr/local/bin/claude-setup && echo 'user mcps removed'" \
        "user mcps removed"
}

# Test: claude-setup contains MCP passthrough logic
test_mcp_passthrough_logic() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify derive_mcp_name_from_package function exists
    assert_command_in_container "$image" \
        "grep -q 'derive_mcp_name_from_package' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has derive func'" \
        "has derive func"

    # Verify passthrough logic for unknown packages
    assert_command_in_container "$image" \
        "grep -q 'Passthrough' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has passthrough'" \
        "has passthrough"
}

# Test: HTTP MCP auth injection helpers exist in built image
test_http_mcp_auth_injection() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify inject_mcp_headers function exists in claude-setup
    assert_command_in_container "$image" \
        "grep -q 'inject_mcp_headers' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has inject headers'" \
        "has inject headers"

    # Verify inject_mcp_auth_header function exists
    assert_command_in_container "$image" \
        "grep -q 'inject_mcp_auth_header' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has inject auth'" \
        "has inject auth"

    # Verify CLAUDE_MCP_AUTO_AUTH is checked
    assert_command_in_container "$image" \
        "grep -q 'CLAUDE_MCP_AUTO_AUTH' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has auto auth'" \
        "has auto auth"
}

# Test: Pipe-delimited header support in HTTP MCP parsing
test_pipe_delimited_headers() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify pipe-delimited header parsing
    assert_command_in_container "$image" \
        "grep -q 'http_headers_str' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has header parsing'" \
        "has header parsing"

    # Verify jq is used for header injection into ~/.claude.json
    assert_command_in_container "$image" \
        "grep -q 'mcpServers\[\$name\]' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has jq injection'" \
        "has jq injection"
}

# Test: Auto memory directory persisted in settings.json
test_auto_memory_directory() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify settings.json exists
    assert_command_in_container "$image" \
        "test -f /home/developer/.claude/settings.json && echo 'exists'" \
        "exists"

    # Verify autoMemoryDirectory is set to WORKING_DIR/.claude/memory
    assert_command_in_container "$image" \
        "jq -r '.autoMemoryDirectory' /home/developer/.claude/settings.json" \
        "/workspace/test-claude-code-setup/.claude/memory"
}

# Test: Default read permissions for skills, agents, memory in settings.json
test_default_read_permissions() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify permissions.allow array exists and has 6 entries
    assert_command_in_container "$image" \
        "/usr/bin/jq -r '.permissions.allow | length' /home/developer/.claude/settings.json" \
        "6"

    # Verify user-level skill permission
    assert_command_in_container "$image" \
        "/usr/bin/jq -e '.permissions.allow | index(\"Read(~/.claude/skills/**)\") != null' /home/developer/.claude/settings.json && echo 'found'" \
        "found"

    # Verify project-level agent permission
    assert_command_in_container "$image" \
        "/usr/bin/jq -e '.permissions.allow | index(\"Read(.claude/agents/**)\") != null' /home/developer/.claude/settings.json && echo 'found'" \
        "found"
}

# Test: Connect timeout env default in settings.json
test_connect_timeout_default() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify env.CLAUDE_CODE_CONNECT_TIMEOUT_MS is set to the 10-minute default
    assert_command_in_container "$image" \
        "/usr/bin/jq -r '.env.CLAUDE_CODE_CONNECT_TIMEOUT_MS' /home/developer/.claude/settings.json" \
        "600000"
}

# Test: settings.json carries no hooks key. The golem-notify Notification hook
# wiring was removed from claude-code-setup.sh in #611 (the hook now ships in the
# librarian workflow plugin, which auto-wires itself). This is a regression guard
# so a future accidental re-introduction of `.hooks.Notification` into the jq
# expression is caught.
test_settings_has_no_hooks() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    assert_command_in_container "$image" \
        "/usr/bin/jq 'has(\"hooks\")' /home/developer/.claude/settings.json" \
        "false"
}

# Test: claude-setup contains auto-detect logic
test_auto_detect_logic() {
    local image="${IMAGE_TO_TEST:-test-claude-code-setup-$$}"

    # Verify auto-detect environment variable
    assert_command_in_container "$image" \
        "grep -q 'CLAUDE_AUTO_DETECT_MCPS' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has auto detect'" \
        "has auto detect"

    # Verify git remote inspection
    assert_command_in_container "$image" \
        "grep -q 'git.*remote' /usr/local/lib/claude/claude-mcp-lib.sh && echo 'has git remote check'" \
        "has git remote check"
}

# Run all tests
run_test test_claude_code_setup_with_node "Claude Code setup with dev-tools + Node.js"
run_test test_claude_setup_command "claude-setup command exists"
run_test test_correct_marketplace "claude-setup uses correct marketplace"
run_test test_plugin_names "claude-setup uses correct plugin names"
run_test test_figma_mcp "Figma MCP is configured"
run_test test_extra_mcp_config "Extra MCP servers configured via CLAUDE_EXTRA_MCPS"
run_test test_mcp_idempotency "MCP configuration is idempotent"
run_test test_plugin_auth_check "Plugin installation has auth check"
run_test test_marketplace_availability_detection "Marketplace availability detection"
run_test test_anthropic_model_export "ANTHROPIC_MODEL environment variable export"
run_test test_watcher_token_support "claude-auth-watcher ANTHROPIC_AUTH_TOKEN support"
run_test test_bashrc_hook_token_support "bashrc hook ANTHROPIC_AUTH_TOKEN support"
run_test test_watcher_op_resolution "claude-auth-watcher OP ref resolution"
run_test test_setup_op_resolution "claude-setup OP ref resolution"
run_test test_user_mcps_deprecated "CLAUDE_USER_MCPS deprecated from claude-setup"
run_test test_mcp_passthrough_logic "claude-setup contains MCP passthrough logic"
run_test test_http_mcp_auth_injection "HTTP MCP auth injection helpers exist"
run_test test_pipe_delimited_headers "Pipe-delimited header support"
run_test test_auto_memory_directory "Auto memory directory persisted in settings.json"
run_test test_default_read_permissions "Default read permissions in settings.json"
run_test test_connect_timeout_default "Connect timeout default in settings.json"
run_test test_settings_has_no_hooks "settings.json has no hooks key (golem-notify wiring removed, #611)"
run_test test_auto_detect_logic "claude-setup contains auto-detect logic"

# Skip tests that require building new images if using pre-built image
if [ -z "${IMAGE_TO_TEST:-}" ]; then
    run_test test_enabled_features_config "Build-time config file created with correct flags"
    run_test test_mcp_requires_node "MCP not installed without Node.js"
    run_test test_extra_mcps_installed "Extra MCP servers installed with CLAUDE_EXTRA_MCPS"
    run_test test_unknown_mcp_graceful "Unknown MCP server name handled gracefully"
    run_test test_anthropic_auth_token_detection "ANTHROPIC_AUTH_TOKEN detection"
    run_test test_claude_channel_default "CLAUDE_CHANNEL default value"
fi

# Generate test report
generate_report
