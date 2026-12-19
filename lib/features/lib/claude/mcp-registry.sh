#!/bin/bash
# MCP Server Registry - Maps short names to packages and configuration
#
# Description:
#   Provides a registry of optional MCP servers that can be installed via
#   the CLAUDE_EXTRA_MCPS build argument or runtime environment variable.
#   Each entry maps a short name to its package and claude mcp add arguments.
#   Supports both npm packages (via npx) and Python packages (via uvx).
#
# Usage:
#   source mcp-registry.sh
#   mcp_registry_get_npm_package "brave-search"  # @modelcontextprotocol/server-brave-search
#   mcp_registry_get_package_type "brave-search"  # npm
#   mcp_registry_get_add_args "brave-search"      # -t stdio brave-search -- npx -y ...
#   mcp_registry_get_env_docs "brave-search"      # BRAVE_API_KEY
#   mcp_registry_is_registered "brave-search"      # returns 0 (true)
#
# Package types:
#   npm   - installed via `npx -y <pkg>` (the default)
#   uvx   - installed via `uvx <pkg>` (Python)
#   local - a binary already on PATH in the image (no install step); the add
#           args invoke it directly. Used by codegraph (/usr/local/bin/codegraph).
#           Local entries have NO npm package, so mcp_registry_get_npm_package
#           returns non-zero for them — registration is keyed off the package
#           type instead (see mcp_registry_is_registered).
#
# Adding a new MCP server:
#   Add a case to each of the five functions below. No other files need changes.
#
# Secrets (#1870): entries that need a credential do NOT use `-e 'VAR=${VAR}'`.
# Shells no longer export resolved OP_*_REF secrets (an editor env probe would
# copy them onto host-visible `docker exec -e` argv), so claude's own env may
# not carry them. Instead the server command is wrapped in
# /usr/local/bin/with-op-secrets, which injects the named secret into that one
# process from the env or the 0600 OP secrets cache at server startup:
#   -- /usr/local/bin/with-op-secrets DEST[=SRC]... -- <server command>
# Configs written before #1870 are migrated by claude-setup via
# mcp_registry_entry_is_stale.
#

# Get the npm package name for an MCP server
# Usage: mcp_registry_get_npm_package <name>
# Returns: npm package name on stdout, exit 1 if not registered
mcp_registry_get_npm_package() {
    local name="${1:-}"
    case "$name" in
        brave-search)
            echo "@modelcontextprotocol/server-brave-search"
            ;;
        fetch)
            echo "@modelcontextprotocol/server-fetch"
            ;;
        memory)
            echo "@modelcontextprotocol/server-memory"
            ;;
        sequential-thinking)
            echo "@modelcontextprotocol/server-sequential-thinking"
            ;;
        git)
            echo "@modelcontextprotocol/server-git"
            ;;
        github)
            echo "@modelcontextprotocol/server-github"
            ;;
        gitlab)
            echo "@modelcontextprotocol/server-gitlab"
            ;;
        sentry)
            echo "@sentry/mcp-server"
            ;;
        perplexity)
            echo "@perplexity-ai/mcp-server"
            ;;
        kagi)
            echo "kagimcp"
            ;;
        *)
            return 1
            ;;
    esac
}

# Get the package type for an MCP server (npm or uvx)
# Usage: mcp_registry_get_package_type <name>
# Returns: "npm" or "uvx" on stdout, exit 1 if not registered
mcp_registry_get_package_type() {
    local name="${1:-}"
    case "$name" in
        kagi)
            echo "uvx"
            ;;
        codegraph)
            echo "local"
            ;;
        brave-search | fetch | memory | sequential-thinking | git | github | gitlab | sentry | perplexity)
            echo "npm"
            ;;
        *)
            return 1
            ;;
    esac
}

# Get the claude mcp add arguments for an MCP server
# Usage: mcp_registry_get_add_args <name>
# Returns: arguments for claude mcp add on stdout, exit 1 if not registered
# Note: The server name is included as part of the args
# Credentialed entries wrap the command in with-op-secrets (see header, #1870).
mcp_registry_get_add_args() {
    local name="${1:-}"
    case "$name" in
        brave-search)
            echo "-t stdio brave-search -- /usr/local/bin/with-op-secrets BRAVE_API_KEY -- npx -y @modelcontextprotocol/server-brave-search"
            ;;
        fetch)
            echo "-t stdio fetch -- npx -y @modelcontextprotocol/server-fetch"
            ;;
        memory)
            echo "-t stdio memory -- npx -y @modelcontextprotocol/server-memory"
            ;;
        sequential-thinking)
            echo "-t stdio sequential-thinking -- npx -y @modelcontextprotocol/server-sequential-thinking"
            ;;
        git)
            echo "-t stdio git -- npx -y @modelcontextprotocol/server-git"
            ;;
        github)
            echo "-t stdio github -- /usr/local/bin/with-op-secrets GITHUB_PERSONAL_ACCESS_TOKEN=GITHUB_TOKEN -- npx -y @modelcontextprotocol/server-github"
            ;;
        gitlab)
            echo "-t stdio gitlab -- /usr/local/bin/with-op-secrets GITLAB_PERSONAL_ACCESS_TOKEN=GITLAB_TOKEN -- npx -y @modelcontextprotocol/server-gitlab"
            ;;
        sentry)
            echo "-t stdio sentry -- /usr/local/bin/with-op-secrets SENTRY_ACCESS_TOKEN -- npx -y @sentry/mcp-server"
            ;;
        perplexity)
            echo "-t stdio perplexity -- /usr/local/bin/with-op-secrets PERPLEXITY_API_KEY -- npx -y @perplexity-ai/mcp-server"
            ;;
        kagi)
            echo "-t stdio kagi -- /usr/local/bin/with-op-secrets KAGI_API_KEY -- uvx --python 3.13 kagimcp"
            ;;
        codegraph)
            # Local binary (not npx/uvx). Serves the per-project knowledge graph
            # over stdio; the index lives in <project>/.codegraph (symlinked to a
            # cache volume by the dev-tools first-startup hook).
            echo "-t stdio codegraph -- /usr/local/bin/codegraph serve --mcp"
            ;;
        *)
            return 1
            ;;
    esac
}

# Get documentation of required environment variables for an MCP server
# Usage: mcp_registry_get_env_docs <name>
# Returns: env var documentation on stdout (empty string if none required)
mcp_registry_get_env_docs() {
    local name="${1:-}"
    case "$name" in
        brave-search)
            echo "BRAVE_API_KEY"
            ;;
        fetch)
            echo ""
            ;;
        memory)
            echo "MEMORY_FILE_PATH (optional)"
            ;;
        sequential-thinking)
            echo ""
            ;;
        git)
            echo ""
            ;;
        github)
            echo "GITHUB_TOKEN"
            ;;
        gitlab)
            echo "GITLAB_TOKEN, GITLAB_API_URL (optional, defaults to gitlab.com)"
            ;;
        sentry)
            echo "SENTRY_ACCESS_TOKEN"
            ;;
        perplexity)
            echo "PERPLEXITY_API_KEY"
            ;;
        kagi)
            echo "KAGI_API_KEY"
            ;;
        codegraph)
            echo ""
            ;;
        *)
            echo ""
            ;;
    esac
}

# Check if an MCP server name is registered
# Usage: mcp_registry_is_registered <name>
# Returns: 0 if registered, 1 if not
# Keyed off the package type (not the npm package) so "local" binary entries
# like codegraph — which have no npm package — register correctly.
mcp_registry_is_registered() {
    local name="${1:-}"
    mcp_registry_get_package_type "$name" >/dev/null 2>&1
}

# List all registered MCP server names
# Usage: mcp_registry_list
# Returns: space-separated list of registered names
mcp_registry_list() {
    echo "brave-search fetch memory sequential-thinking git github gitlab sentry perplexity kagi codegraph"
}

# Whether a configured MCP server predates the with-op-secrets wrapper (#1870)
# Usage: mcp_registry_entry_is_stale <wanted-add-args> <configured-line>
#   <wanted-add-args> are the args about to be passed to `claude mcp add`
#   (space-joined); <configured-line> is the server's line from
#   `claude mcp list` ("name: command args - status").
# Returns: 0 only when the wanted args use with-op-secrets AND the configured
#          line's command is exactly the registry's own legacy (unwrapped)
#          command — the server command that follows the wrapper's final `--`.
#          1 otherwise. A user's custom server that merely reuses a registry
#          name runs a different command, so it is never removed.
mcp_registry_entry_is_stale() {
    local wanted="${1:-}" line="${2:-}"
    case "$wanted" in
        *with-op-secrets*) ;;
        *) return 1 ;;
    esac
    case "$line" in
        '' | *with-op-secrets*) return 1 ;;
    esac
    # Registry server command = everything after the last " -- " separator.
    local server_cmd="${wanted##* -- }"
    [ -n "$server_cmd" ] && [ "$server_cmd" != "$wanted" ] || return 1
    # Configured command = the line minus its "name: " prefix and its
    # " - <status>" suffix. Require an EXACT match, so a user's customised
    # entry (extra flags, other package) is never replaced.
    local configured="${line#*: }"
    case "$configured" in
        "$server_cmd" | "$server_cmd - "*) return 0 ;;
    esac
    return 1
}
