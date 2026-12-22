#!/bin/bash
# claude-mcp-lib.sh - MCP server configuration helpers for claude-setup
#
# Sourced by claude-setup (#1894); defines functions only, so tests source it
# directly. Callers provide MCP_REGISTRY (path to mcp-registry.sh) and, for
# credentialed registry entries, the mcp_registry_* functions it defines.

# _trim, _unquote and _unquote_list come from claude-trim-lib.sh beside this
# file, shared with claude-plugin-lib.sh (#2008). Sourced here too because this
# lib is sourced on its own by tests; CLAUDE_TRIM_LIB overrides the path. Unlike
# `echo "$x" | xargs`, _trim does not interpret quotes or backslashes, so a
# header value like `say "hi"` or `a\b` survives.
case "${BASH_SOURCE[0]}" in
    */*) _claude_trim_lib="${BASH_SOURCE[0]%/*}/claude-trim-lib.sh" ;;
    *) _claude_trim_lib="./claude-trim-lib.sh" ;;
esac
_claude_trim_lib="${CLAUDE_TRIM_LIB:-$_claude_trim_lib}"
if [ ! -r "$_claude_trim_lib" ]; then
    echo "ERROR: required library not found: $_claude_trim_lib" >&2
    echo "       Reinstall the claude-code-setup feature, or set CLAUDE_TRIM_LIB." >&2
    unset _claude_trim_lib
    return 1
fi
# shellcheck source=claude-trim-lib.sh
source "$_claude_trim_lib"
unset _claude_trim_lib

# True when an Anthropic token is available for MCP auto-auth: the env var, or
# a non-empty token file. ANTHROPIC_AUTH_TOKEN_FILE overrides the file path
# (the same override 95-claude-env.sh writes through), so tests can point it at
# scratch instead of inheriting the container's real /dev/shm file (#1999).
_mcp_auth_token_available() {
    [ -n "${ANTHROPIC_AUTH_TOKEN:-}" ] ||
        [ -s "${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}" ]
}

# Pattern matching function (testable - takes list output as parameter)
# Output format from 'claude mcp list':
#   servername: npx -y @modelcontextprotocol/server-xxx - running
#   another-server: command args - stopped
_match_mcp_server_in_list() {
    local server_name="$1"
    local list_output="$2"
    # Match: server name at start of line followed by colon
    echo "$list_output" | command grep -qE "^${server_name}:" 2>/dev/null
}

has_mcp_server() {
    local server_name="$1"
    local list_output
    list_output=$(claude mcp list 2>/dev/null) || return 1
    _match_mcp_server_in_list "$server_name" "$list_output"
}

add_mcp_server() {
    local server_name="$1"
    shift
    local args=("$@")

    local list_output migrated=false
    list_output=$(claude mcp list 2>/dev/null) || list_output=""
    if _match_mcp_server_in_list "$server_name" "$list_output"; then
        # #1870: re-add a credentialed server configured before it was wrapped
        # in with-op-secrets (its `${VAR}` would now resolve to empty).
        if declare -f mcp_registry_entry_is_stale >/dev/null &&
            mcp_registry_entry_is_stale "${args[*]}" \
                "$(echo "$list_output" | command grep -E "^${server_name}:" | command head -n1)" &&
            claude mcp remove -s user "$server_name" >/dev/null 2>&1; then
            echo "  - Migrating $server_name to point-of-use secrets (#1870)..."
            migrated=true
        else
            echo "    ✓ $server_name (already configured)"
            return 0
        fi
    fi

    echo "  - Adding $server_name..."
    local output
    if output=$(claude mcp add -s user "${args[@]}" 2>&1); then
        echo "    ✓ $server_name added"
        return 0
    else
        # Check if it's actually an "already exists" message (not a real failure)
        if echo "$output" | command grep -q "already exists"; then
            echo "    ✓ $server_name (already configured)"
            return 0
        fi
        echo "    ⚠ Failed to add $server_name"
        if [ "$migrated" = "true" ]; then
            # The legacy entry is already removed (`claude mcp add` refuses an
            # existing name, so it cannot be added first); it was unusable
            # anyway once shells stopped exporting its secret. Say so loudly.
            echo "    ⚠ $server_name: legacy entry was removed for migration and the re-add failed;"
            echo "      it is now NOT configured — re-run claude-setup to restore it"
        fi
        echo "$output" | command sed 's/^/      /' | command head -3
        return 1
    fi
}

# ============================================================================
# MCP Helper: Inject headers into HTTP MCP server config via jq
# ============================================================================
inject_mcp_headers() {
    local server_name="$1"
    local headers_str="$2"
    local config_file="$HOME/.claude.json"

    [ -z "$headers_str" ] && return 0

    # Ensure config file exists with valid JSON
    if [ ! -f "$config_file" ]; then
        echo '{}' >"$config_file"
    fi

    # Parse pipe-delimited headers and inject via jq
    IFS='|' read -ra HEADER_PAIRS <<<"$headers_str"
    for header_pair in "${HEADER_PAIRS[@]}"; do
        header_pair=$(_trim "$header_pair")
        [ -z "$header_pair" ] && continue

        # Without a colon both expansions below return the whole segment, which
        # would write a bogus `Seg: Seg` header. The segment is not echoed: a
        # mistyped `Authorization Bearer <token>` would leak into the log.
        if [[ "$header_pair" != *:* ]]; then
            echo "    ⚠ Skipping malformed header for $server_name (no colon)"
            continue
        fi

        # Split on first colon only (value may contain colons)
        local header_key="${header_pair%%:*}"
        local header_value="${header_pair#*:}"
        header_key=$(_trim "$header_key")
        header_value=$(_trim "$header_value")

        [ -z "$header_key" ] && continue

        # Values are sent literally (#2007), so `Authorization: "Bearer x"`
        # puts the quotes on the wire. Warn but keep the value as given; it is
        # not echoed because it may be a secret.
        if [ "$(_unquote "$header_value")" != "$header_value" ]; then
            echo "    ⚠ Header $header_key for $server_name is wrapped in quotes; they are sent literally"
        fi

        local tmp_file
        tmp_file=$(mktemp)
        if jq --arg name "$server_name" --arg key "$header_key" --arg val "$header_value" \
            '.mcpServers[$name].headers[$key] = $val' \
            "$config_file" >"$tmp_file" 2>/dev/null; then
            mv "$tmp_file" "$config_file"
        else
            rm -f "$tmp_file"
            echo "    ⚠ Failed to inject header $header_key for $server_name"
        fi
    done
}

# ============================================================================
# MCP Helper: Auto-inject Authorization header for HTTP MCP servers
# ============================================================================
inject_mcp_auth_header() {
    local server_name="$1"
    local config_file="$HOME/.claude.json"

    # Ensure config file exists with valid JSON
    if [ ! -f "$config_file" ]; then
        echo '{}' >"$config_file"
    fi

    # Skip if Authorization header already exists
    if jq -e --arg name "$server_name" \
        '.mcpServers[$name].headers.Authorization // empty' \
        "$config_file" >/dev/null 2>&1; then
        return 0
    fi

    # Write the ${ANTHROPIC_AUTH_TOKEN} env var reference (not the literal value)
    local tmp_file
    tmp_file=$(mktemp)
    if jq --arg name "$server_name" \
        '.mcpServers[$name].headers.Authorization = "Bearer ${ANTHROPIC_AUTH_TOKEN}"' \
        "$config_file" >"$tmp_file" 2>/dev/null; then
        mv "$tmp_file" "$config_file"
        echo "    ✓ Auto-injected Authorization header for $server_name"
    else
        rm -f "$tmp_file"
        echo "    ⚠ Failed to auto-inject Authorization header for $server_name"
    fi
}

# ============================================================================
# MCP Helper: Derive short name from npm package
# ============================================================================
derive_mcp_name_from_package() {
    local pkg="$1"
    # Extract last segment after / (e.g., @foo/bar-server -> bar-server)
    echo "${pkg##*/}"
}

# ============================================================================
# MCP Helper: Configure a single MCP from a JSON object
# ============================================================================
# Handles object entries from JSON config files:
#   {"name":"myserver","type":"http","url":"https://...","headers":{"Auth":"Bearer tok"}}
#   {"name":"myserver","type":"stdio","command":"npx","args":["-y","@pkg/server"]}
configure_mcp_from_json_object() {
    local json="$1"
    local name type url command_bin
    name=$(echo "$json" | command jq -r '.name // empty')
    type=$(echo "$json" | command jq -r '.type // "stdio"')

    if [ -z "$name" ]; then
        echo "  ⚠ Skipping MCP object with no 'name' field"
        return 1
    fi

    if [ "$type" = "http" ]; then
        url=$(echo "$json" | command jq -r '.url // empty')
        if [ -z "$url" ]; then
            echo "  ⚠ HTTP MCP '$name' missing 'url'"
            return 1
        fi
        # Normalize URL: ensure trailing slash
        [[ "$url" != */ ]] && url="${url}/"
        # Validate URL scheme
        if [[ "$url" =~ ^https:// ]]; then
            : # HTTPS always allowed
        elif [[ "$url" =~ ^http://(localhost|127\.0\.0\.1|\[::1\]|host\.docker\.internal)(:|/) ]]; then
            : # HTTP allowed for localhost only
        else
            echo "  ⚠ Skipping HTTP MCP '$name': URL must be https:// or http://localhost"
            return 1
        fi
        echo "  - HTTP MCP (JSON): $name -> $url"
        add_mcp_server "$name" -t http "$name" "$url" || true

        # Inject headers from JSON object
        local headers_json
        headers_json=$(echo "$json" | command jq -c '.headers // empty')
        if [ -n "$headers_json" ] && [ "$headers_json" != "null" ] && [ "$headers_json" != "" ]; then
            local key val has_auth=false
            while IFS=$'\t' read -r key val; do
                [ -z "$key" ] && continue
                local tmp_file
                tmp_file=$(mktemp)
                if command jq --arg name "$name" --arg key "$key" --arg val "$val" \
                    '.mcpServers[$name].headers[$key] = $val' \
                    ~/.claude.json >"$tmp_file" 2>/dev/null; then
                    mv "$tmp_file" ~/.claude.json
                else
                    rm -f "$tmp_file"
                fi
                [[ "${key,,}" == "authorization" ]] && has_auth=true
            done < <(echo "$headers_json" | command jq -r 'to_entries[] | [.key, .value] | @tsv')

            if [ "$has_auth" = "false" ] &&
                [ "${CLAUDE_MCP_AUTO_AUTH:-true}" != "false" ] &&
                _mcp_auth_token_available; then
                inject_mcp_auth_header "$name"
            fi
        else
            # No explicit headers — auto-inject auth if available
            if [ "${CLAUDE_MCP_AUTO_AUTH:-true}" != "false" ] &&
                _mcp_auth_token_available; then
                inject_mcp_auth_header "$name"
            fi
        fi
    else
        # stdio type
        command_bin=$(echo "$json" | command jq -r '.command // empty')
        if [ -z "$command_bin" ]; then
            echo "  ⚠ stdio MCP '$name' missing 'command'"
            return 1
        fi
        local -a args_array=()
        while IFS= read -r arg; do
            [ -n "$arg" ] && args_array+=("$arg")
        done < <(echo "$json" | command jq -r '.args[]? // empty')
        echo "  - stdio MCP (JSON): $name -> $command_bin ${args_array[*]}"
        add_mcp_server "$name" -t stdio "$name" -- "$command_bin" "${args_array[@]}" || true
    fi
}

# ============================================================================
# MCP Helper: Configure a comma-separated list of MCPs (registry + passthrough)
# ============================================================================
# $3 is true when the caller split the list itself and an earlier entry had
# headers (see _maybe_header_tail)
configure_mcp_list() {
    local mcp_list
    mcp_list=$(_unquote_list "$1")
    local label="$2"
    local headers_seen="${3:-false}" after_headers

    [ -z "$mcp_list" ] && return 0

    echo "Configuring ${label}..."

    # Handle JSON array input (from _FILE config). After headers a leading `[` is
    # not a JSON list but possibly part of a header value (#2025)
    if [[ "$mcp_list" == "["* && "$headers_seen" != "true" ]]; then
        local item_count
        item_count=$(echo "$mcp_list" | command jq 'length' 2>/dev/null) || item_count=0
        local i=0
        while [ $i -lt "$item_count" ]; do
            local item_json item_type
            item_json=$(echo "$mcp_list" | command jq -c ".[$i]")
            item_type=$(echo "$item_json" | command jq -r 'type')
            if [ "$item_type" = "string" ]; then
                # String entry: treat as registry name or name=url|headers (same as CSV)
                local item_str
                item_str=$(echo "$item_json" | command jq -r '.')
                configure_mcp_list "$item_str" "$label"
            elif [ "$item_type" = "object" ]; then
                configure_mcp_from_json_object "$item_json"
            else
                echo "  ⚠ Skipping MCP entry at index $i: unsupported type '$item_type'"
            fi
            i=$((i + 1))
        done
        return 0
    fi

    local registry="$MCP_REGISTRY"
    local has_registry=false
    if [ -f "$registry" ]; then
        # shellcheck source=/dev/null
        source "$registry"
        has_registry=true
    fi

    local required_env_vars=""
    local entry_no=0 entry_label
    # A newline separates entries too, as in _split_mcp_list (#2008)
    IFS=',' read -ra MCP_ITEMS <<<"$(_mcp_lines_to_commas "$mcp_list")"
    for mcp_entry in "${MCP_ITEMS[@]}"; do
        # Trim and drop one pair of wrapping quotes, without xargs: header
        # values after `|` must keep their inner quotes/backslashes (#1996)
        mcp_entry=$(_trim "$(_unquote "$(_trim "$mcp_entry")")")
        [ -z "$mcp_entry" ] && continue
        entry_no=$((entry_no + 1))
        # No number for a lone entry: claude-setup passes CLAUDE_MCPS one entry
        # per call, where it would always read 1 (#2008)
        entry_label=""
        [ "${#MCP_ITEMS[@]}" -gt 1 ] && entry_label=" entry $entry_no"
        after_headers="$headers_seen"
        [[ "$mcp_entry" == *"|"* ]] && headers_seen=true

        # Check for name=url syntax (HTTP MCP servers), with optional pipe-delimited headers
        # Format: name=url or name=url|Header1:Value1|Header2:Value2
        if [[ "$mcp_entry" == *=http://* ]] || [[ "$mcp_entry" == *=https://* ]]; then
            local http_name="${mcp_entry%%=*}"
            # Validate server name: must be non-empty, alphanumeric with hyphens/underscores
            if [[ ! "$http_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ ]]; then
                echo "  ⚠ Skipping HTTP MCP${entry_label} with invalid name: '$(_loggable_name "$mcp_entry")'"
                continue
            fi
            local http_rest="${mcp_entry#*=}"
            # Split on pipe: first segment is URL, remaining are headers
            local http_url
            http_url=$(_trim "${http_rest%%|*}")
            # Normalize URL: ensure trailing slash to avoid redirect chains
            # that strip Authorization headers (HTTPS->HTTP redirect security)
            [[ "$http_url" != */ ]] && http_url="${http_url}/"
            # Validate URL scheme: only http:// (localhost only) and https://
            if [[ "$http_url" =~ ^https:// ]]; then
                : # HTTPS always allowed
            elif [[ "$http_url" =~ ^http://(localhost|127\.0\.0\.1|\[::1\]|host\.docker\.internal)(:|/) ]]; then
                : # HTTP allowed for localhost only
            else
                echo "  ⚠ Skipping HTTP MCP '$http_name': URL must be https:// or http://localhost"
                continue
            fi
            local http_headers_str=""
            if [[ "$http_rest" == *"|"* ]]; then
                http_headers_str="${http_rest#*|}"
            fi
            echo "  - HTTP MCP: $http_name -> $http_url"
            add_mcp_server "$http_name" -t http "$http_name" "$http_url" || true

            # Inject explicit pipe-delimited headers
            local has_explicit_auth=false
            if [ -n "$http_headers_str" ]; then
                # Check if Authorization was explicitly provided before injecting
                if echo "$http_headers_str" | command grep -qiE '(^|[|])[[:space:]]*Authorization[[:space:]]*:'; then
                    has_explicit_auth=true
                fi
                inject_mcp_headers "$http_name" "$http_headers_str"
            fi

            # Auto-inject auth header when:
            # - No explicit Authorization header was provided
            # - CLAUDE_MCP_AUTO_AUTH is not disabled (default: true)
            # - ANTHROPIC_AUTH_TOKEN is available (env or secure file)
            if [ "$has_explicit_auth" = "false" ] &&
                [ "${CLAUDE_MCP_AUTO_AUTH:-true}" != "false" ] &&
                _mcp_auth_token_available; then
                inject_mcp_auth_header "$http_name"
            fi
            continue
        fi

        local mcp_name="$mcp_entry"
        if [ "$has_registry" = "true" ] && mcp_registry_is_registered "$mcp_name"; then
            # Known name: use registry
            # Split registry args into array (safe: add_args comes from hardcoded registry strings)
            add_args=$(mcp_registry_get_add_args "$mcp_name")
            eval "local add_args_array=($add_args)"
            # shellcheck disable=SC2154  # add_args_array is assigned via the eval above (shellcheck can't trace it)
            add_mcp_server "$mcp_name" "${add_args_array[@]}" || true

            env_docs=$(mcp_registry_get_env_docs "$mcp_name")
            if [ -n "$env_docs" ]; then
                required_env_vars="${required_env_vars:+$required_env_vars, }${mcp_name}: ${env_docs}"
            fi
        elif _maybe_header_tail "$mcp_entry" "$after_headers"; then
            # Not echoed, and never handed to npx: it may be part of a secret
            echo "  ⚠ Skipping MCP${entry_label}: it follows an entry with headers and may be part of a header value (not shown)"
            echo "    List npm packages before entries with headers. A header value with a comma needs the JSON file form (CLAUDE_EXTRA_MCPS_FILE)."
        else
            # Unknown name: passthrough as npx -y <package>
            # Validate npm package name to prevent command injection
            if [[ ! "$mcp_name" =~ ^[@a-zA-Z0-9][-a-zA-Z0-9_./@]*$ ]]; then
                # A stray header fragment lands here and may be part of a token.
                # What fails this check does not have the shape of a name, so it
                # prints as (hidden) (#2008)
                echo "  ⚠ Skipping MCP${entry_label} with invalid package name: '$(_loggable_name "$mcp_name")'"
                continue
            fi
            local short_name
            short_name=$(derive_mcp_name_from_package "$mcp_name")
            echo "  - Passthrough: $mcp_name (as $short_name via npx)"
            add_mcp_server "$short_name" -t stdio "$short_name" -- npx -y "$mcp_name" || true
        fi
    done

    if [ -n "$required_env_vars" ]; then
        echo ""
        echo "  Required environment variables for ${label}:"
        echo "    $required_env_vars"
    fi
    echo ""
}

# ============================================================================
# MCP Helper: Install one default MCP (CLAUDE_MCPS entry)
# ============================================================================
# Special-case filesystem and figma-desktop; others go through configure_mcp_list
# $2 is true when an earlier entry of the list had headers (#2025)
_install_default_mcp() {
    local mcp_name="$1"
    case "$mcp_name" in
        filesystem)
            add_mcp_server "filesystem" -t stdio "filesystem" -- npx -y @modelcontextprotocol/server-filesystem /workspace || true
            ;;
        figma-desktop)
            add_mcp_server "figma-desktop" -t http "figma-desktop" "http://host.docker.internal:3845/mcp" || true
            ;;
        codegraph)
            # Local-binary MCP (code knowledge graph). Only wire it up when the
            # binary is actually installed (dev-tools feature); skip cleanly on
            # minimal images so a default-on entry never errors.
            if command -v codegraph >/dev/null 2>&1; then
                configure_mcp_list "codegraph" "Default MCP server"
            else
                echo "  - codegraph not installed; skipping (enable INCLUDE_DEV_TOOLS)"
            fi
            ;;
        *)
            # Delegate to configure_mcp_list for registry/passthrough resolution
            configure_mcp_list "$mcp_name" "Default MCP server" "${2:-false}"
            ;;
    esac
}

# ============================================================================
# Auto-detect GitHub/GitLab MCP from git remotes
# ============================================================================
# Inspects git repos under /workspace to auto-add platform MCPs when the
# corresponding token env var is set. Opt-out: CLAUDE_AUTO_DETECT_MCPS=false
# Sets the globals DETECTED_GITHUB / DETECTED_GITLAB, then adds the matching
# platform MCPs via _add_detected_forge_mcps.
autodetect_forge_mcps() {
    if [ "${CLAUDE_AUTO_DETECT_MCPS:-true}" = "false" ] || [ ! -f "$MCP_REGISTRY" ]; then
        return 0
    fi
    local git_dir repo_dir remote_urls
    # Ensure registry is sourced
    if ! type mcp_registry_is_registered &>/dev/null; then
        # shellcheck source=/dev/null
        source "$MCP_REGISTRY"
    fi

    DETECTED_GITHUB=false
    DETECTED_GITLAB=false

    # Find git repos under /workspace (limit depth to avoid deep traversal)
    while IFS= read -r git_dir; do
        repo_dir=$(dirname "$git_dir")
        remote_urls=$(git -C "$repo_dir" remote -v 2>/dev/null || true)

        if [ -n "$remote_urls" ]; then
            if echo "$remote_urls" | command grep -qi 'github\.com' 2>/dev/null; then
                DETECTED_GITHUB=true
            fi
            if echo "$remote_urls" | command grep -qiE 'gitlab\.com|gitlab\.' 2>/dev/null; then
                DETECTED_GITLAB=true
            fi
        fi
    done < <(find /workspace -maxdepth 4 -name .git -type d 2>/dev/null)

    _add_detected_forge_mcps

    echo ""
}

# _add_detected_forge_mcps — add the github/gitlab MCP for each DETECTED_* forge
# that has a token (or an OP_*_TOKEN_REF). Split out so tests can drive the
# token gate without scanning /workspace.
_add_detected_forge_mcps() {
    if [ "$DETECTED_GITHUB" = "true" ]; then
        # OP_GITHUB_TOKEN_REF counts too: shells no longer export the resolved
        # value (#1870); the github MCP fetches it via with-op-secrets.
        if [ -n "${GITHUB_TOKEN:-}" ] || [ -n "${OP_GITHUB_TOKEN_REF:-}" ]; then
            echo "Auto-detected GitHub remote with GITHUB_TOKEN set"
            add_args=$(mcp_registry_get_add_args "github")
            eval "add_args_array=($add_args)"
            add_mcp_server "github" "${add_args_array[@]}" || true
        else
            echo "  Auto-detected GitHub remote but GITHUB_TOKEN not set (skipping github MCP)"
        fi
    fi

    if [ "$DETECTED_GITLAB" = "true" ]; then
        if [ -n "${GITLAB_TOKEN:-}" ] || [ -n "${OP_GITLAB_TOKEN_REF:-}" ]; then
            echo "Auto-detected GitLab remote with GITLAB_TOKEN set"
            add_args=$(mcp_registry_get_add_args "gitlab")
            eval "add_args_array=($add_args)"
            add_mcp_server "gitlab" "${add_args_array[@]}" || true
        else
            echo "  Auto-detected GitLab remote but GITLAB_TOKEN not set (skipping gitlab MCP)"
        fi
    fi
}
