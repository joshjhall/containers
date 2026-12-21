#!/usr/bin/env bash
# Behavioural tests for claude-mcp-lib.sh (split out of claude-setup in #1894):
# the HTTP-MCP header helpers, the forge auto-detect gates, and the main entry
# points configure_mcp_list / configure_mcp_from_json_object /
# _install_default_mcp (#1980).
#
# These source the lib and drive the real functions against a scratch $HOME and
# a stub `claude` that records its argv, so a moved-but-broken body cannot pass
# on a comment. Each entry-point case is also run against a sed mutant of a
# mktemp copy of the lib to prove the assertion discriminates.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "claude-mcp-lib behaviour (#1894)"

MCP_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-mcp-lib.sh"
MCP_REGISTRY_SRC="$PROJECT_ROOT/lib/features/lib/claude/mcp-registry.sh"

setup() {
    TEST_TEMP_DIR="$TEST_SCRATCH_BASE/mcp-lib-$$-$RANDOM"
    command mkdir -p "$TEST_TEMP_DIR/home" "$TEST_TEMP_DIR/bin"
    LIB_UNDER_TEST="$MCP_LIB"
    # Stub claude: every call is logged one-per-line; `mcp list` serves
    # $TEST_TEMP_DIR/list; `mcp add` fails while $TEST_TEMP_DIR/add_fails exists.
    {
        printf '#!/bin/bash\n'
        printf 'echo "$*" >>"%s/claude.calls"\n' "$TEST_TEMP_DIR"
        printf '[ "$1 $2" = "mcp list" ] && command cat "%s/list"\n' "$TEST_TEMP_DIR"
        printf '[ "$1 $2" = "mcp add" ] && [ -f "%s/add_fails" ] && { echo boom; exit 1; }\n' "$TEST_TEMP_DIR"
        # Like the real CLI, a successful add leaves a ~/.claude.json behind.
        printf '[ "$1 $2" = "mcp add" ] && [ ! -f "$HOME/.claude.json" ] && echo "{}" >"$HOME/.claude.json"\n'
        printf 'exit 0\n'
    } >"$TEST_TEMP_DIR/bin/claude"
    command chmod +x "$TEST_TEMP_DIR/bin/claude"
    : >"$TEST_TEMP_DIR/list"
    : >"$TEST_TEMP_DIR/claude.calls"
}

teardown() {
    command rm -rf "${TEST_TEMP_DIR:-}" 2>/dev/null || true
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
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR/home" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        MCP_REGISTRY="$MCP_REGISTRY_SRC" "${envs[@]}" \
        bash -c '. "$1"; shift; eval "$1"' _ "$LIB_UNDER_TEST" "$1"
}

# The stub's `mcp add` calls, `;`-joined (list/remove probes dropped).
_adds() {
    command grep '^mcp add' "$TEST_TEMP_DIR/claude.calls" | command paste -sd';' -
}

# jq query against the scratch ~/.claude.json ("" when it does not exist).
_cfg() {
    [ -f "$TEST_TEMP_DIR/home/.claude.json" ] || return 0
    command jq -r "$1" "$TEST_TEMP_DIR/home/.claude.json"
}

# Point _in_lib at a sed mutant of a mktemp copy of the lib and wipe the
# previous run's calls/config. Returns 1 (after failing the test) when sed
# errors, the expression changes nothing, or the mutant no longer parses, so a
# stale or malformed mutation can't pass vacuously (a lib that fails to source
# would satisfy every assert_not_equals below for the wrong reason).
_use_mutant() {
    local m
    m=$(command mktemp "$TEST_TEMP_DIR/mutant.XXXXXX")
    if ! command sed -e "$1" "$MCP_LIB" >"$m" || command cmp -s "$MCP_LIB" "$m"; then
        assert_equals "" "mutation did not apply: $1" "mutation applies"
        return 1
    fi
    if ! command bash -n "$m" 2>/dev/null; then
        assert_equals "" "mutant does not parse: $1" "mutant is valid bash"
        return 1
    fi
    LIB_UNDER_TEST="$m"
    : >"$TEST_TEMP_DIR/claude.calls"
    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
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

# ----------------------------------------------------------------------------
# configure_mcp_list / configure_mcp_from_json_object / _install_default_mcp
# (#1980). Each case asserts on the stub's recorded `mcp add` argv and the
# scratch ~/.claude.json, then re-runs against a mutant to prove it bites.
# ----------------------------------------------------------------------------

CODEGRAPH_ADD="mcp add -s user -t stdio codegraph -- /usr/local/bin/codegraph serve --mcp"

test_list_registry_short_name() {
    _in_lib -- 'configure_mcp_list codegraph T' >/dev/null
    assert_equals "$CODEGRAPH_ADD" "$(_adds)" "Registry short name adds the registry's args"

    # shellcheck disable=SC2016  # sed expression, not a shell expansion
    _use_mutant 's/\[ "\$has_registry" = "true" \] && mcp_registry_is_registered "\$mcp_name"/false/' || return
    _in_lib -- 'configure_mcp_list codegraph T' >/dev/null
    assert_not_equals "$CODEGRAPH_ADD" "$(_adds)" "Mutant (registry bypassed) is caught"
}

test_list_npx_passthrough() {
    local want="mcp add -s user -t stdio widget-server -- npx -y @acme/widget-server"
    _in_lib -- 'configure_mcp_list "@acme/widget-server" T' >/dev/null
    assert_equals "$want" "$(_adds)" "Unknown package passes through as npx -y under its short name"

    # shellcheck disable=SC2016
    _use_mutant 's/-- npx -y "\$mcp_name"/-- npx "$mcp_name"/' || return
    _in_lib -- 'configure_mcp_list "@acme/widget-server" T' >/dev/null
    assert_equals "mcp add -s user -t stdio widget-server -- npx @acme/widget-server" "$(_adds)" \
        "Mutant (no -y) is caught"
}

test_list_invalid_package_rejected() {
    _in_lib -- 'configure_mcp_list "bad;pkg" T' >/dev/null
    assert_equals "" "$(_adds)" "Package name with shell metacharacters is never added"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[\[ ! "\$mcp_name" =~ .*$/if false; then/' || return
    _in_lib -- 'configure_mcp_list "bad;pkg" T' >/dev/null
    assert_not_equals "" "$(_adds)" "Mutant (no package validation) is caught"
}

# name=url|K: V — trailing slash appended, header injected, and with no
# explicit Authorization the auto-auth env-var reference is added.
test_list_http_entry_headers_and_auto_auth() {
    local entry='api=https://h.example/mcp|X-Key: v1'
    local want="mcp add -s user -t http api https://h.example/mcp/"
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    assert_equals "$want" "$(_adds)" "HTTP entry added with a trailing-slash URL"
    assert_equals "v1" "$(_cfg '.mcpServers.api.headers["X-Key"]')" "Pipe-delimited header injected"
    # shellcheck disable=SC2016  # literal reference is the expected value
    assert_equals 'Bearer ${ANTHROPIC_AUTH_TOKEN}' "$(_cfg '.mcpServers.api.headers.Authorization')" \
        "Auto-auth reference injected when no explicit Authorization"

    # shellcheck disable=SC2016
    _use_mutant 's#\[\[ "\$http_url" != \*/ \]\] && http_url="\${http_url}/"#:#' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    assert_not_equals "$want" "$(_adds)" "Mutant (no trailing slash) is caught"

    # shellcheck disable=SC2016
    _use_mutant 's/inject_mcp_headers "\$http_name" "\$http_headers_str"/:/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    assert_not_equals "v1" "$(_cfg '.mcpServers.api.headers["X-Key"]')" "Mutant (no header injection) is caught"

    # shellcheck disable=SC2016
    _use_mutant 's/inject_mcp_auth_header "\$http_name"/:/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    # shellcheck disable=SC2016
    assert_not_equals 'Bearer ${ANTHROPIC_AUTH_TOKEN}' "$(_cfg '.mcpServers.api.headers.Authorization')" \
        "Mutant (no auto-auth) is caught"
}

# An explicit authorization header (any case) suppresses auto-auth. Lower-case
# is the discriminating spelling: inject_mcp_auth_header only checks the
# capitalised key, so without the explicit-auth guard it would add a second one.
test_list_http_explicit_auth_skips_auto_auth() {
    local entry='api=https://h.example/mcp|authorization: Bearer mine'
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    assert_equals "Bearer mine" "$(_cfg '.mcpServers.api.headers.authorization')" "Explicit header kept"
    assert_equals "null" "$(_cfg '.mcpServers.api.headers.Authorization')" "No auto-auth header added"

    _use_mutant 's/has_explicit_auth=true/has_explicit_auth=false/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    assert_not_equals "null" "$(_cfg '.mcpServers.api.headers.Authorization')" \
        "Mutant (explicit auth ignored) is caught"
}

test_list_http_invalid_name_rejected() {
    local bad='../escape=https://h.example/,-start=https://h.example/,_start=https://h.example/'
    bad+=',a/b=https://h.example/,name;rm=https://h.example/'
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS="$bad" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "" "$(_adds)" "Invalid HTTP names: no mcp add"

    _in_lib CLAUDE_MCP_AUTO_AUTH=false -- \
        'configure_mcp_list "api_v2=https://h.example/,MyMCP=https://h.example/,a-b_c=https://h.example/" T' >/dev/null
    assert_equals 3 "$(command grep -c '^mcp add -s user -t http ' "$TEST_TEMP_DIR/claude.calls")" \
        "Valid HTTP names are all added"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[\[ ! "\$http_name" =~ .*$/if false; then/' || return
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS="$bad" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_not_equals "" "$(_adds)" "Mutant (no name validation) is caught"
}

# Only https:// anywhere, or http:// to a loopback/docker-host name.
test_list_http_remote_plain_http_rejected() {
    local out
    out=$(_in_lib CLAUDE_MCP_AUTO_AUTH=false -- \
        'configure_mcp_list "evil=http://evil.example/mcp,att=http://attacker.internal:8080/" T')
    assert_equals "" "$(_adds)" "Non-localhost http://: no mcp add"
    assert_contains "$out" "Skipping HTTP MCP 'evil'" "Rejection is reported"

    local ok='a=http://localhost:8080/mcp,b=http://127.0.0.1:4000,c=http://[::1]:8080/mcp/'
    ok+=',d=http://host.docker.internal:8080/mcp,e=https://internal.corp.net:8443/mcp'
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS="$ok" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    local want="mcp add -s user -t http a http://localhost:8080/mcp/;mcp add -s user -t http b http://127.0.0.1:4000/"
    want+=";mcp add -s user -t http c http://[::1]:8080/mcp/;mcp add -s user -t http d http://host.docker.internal:8080/mcp/"
    want+=";mcp add -s user -t http e https://internal.corp.net:8443/mcp/"
    assert_equals "$want" "$(_adds)" "Loopback/docker-host http:// and any https:// accepted"

    # shellcheck disable=SC2016
    _use_mutant 's/elif \[\[ "\$http_url" =~ .*; then/elif true; then/' || return
    _in_lib CLAUDE_MCP_AUTO_AUTH=false -- \
        'configure_mcp_list "evil=http://evil.example/mcp" T' >/dev/null
    assert_contains "$(_adds)" "evil" "Mutant (any http:// host) is caught"
}

# The (:|/) after the host is the boundary: without it a remote name that merely
# STARTS with a loopback name (localhost.evil.example) would get plaintext
# traffic, possibly carrying the auto-auth Bearer reference (#2000).
LOOKALIKE_MCPS='la=http://localhost.evil.example/mcp,lb=http://127.0.0.1.attacker.net/'
# Drops the anchor on both guard lines (list and JSON-object paths).
ANCHOR_MUTANT='s/internal)(:|\/) \]\]/internal) ]]/'

test_list_http_loopback_lookalike_rejected() {
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS="$LOOKALIKE_MCPS" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "" "$(_adds)" "Loopback-lookalike http:// hosts: no mcp add"

    _use_mutant "$ANCHOR_MUTANT" || return
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS="$LOOKALIKE_MCPS" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    local want="mcp add -s user -t http la http://localhost.evil.example/mcp/"
    want+=";mcp add -s user -t http lb http://127.0.0.1.attacker.net/"
    assert_equals "$want" "$(_adds)" "Mutant (no host-boundary anchor) is caught"
}

# JSON array (the _FILE config form): objects route through
# configure_mcp_from_json_object, strings recurse into the CSV path.
test_list_json_objects() {
    local json='[{"name":"j","type":"http","url":"https://j.example/mcp","headers":{"X-Team":"core"}},'
    json+='{"name":"s","command":"uvx","args":["pkg","--flag"]},"@acme/widget-server"]'
    local want="mcp add -s user -t http j https://j.example/mcp/"
    want+=";mcp add -s user -t stdio s -- uvx pkg --flag"
    want+=";mcp add -s user -t stdio widget-server -- npx -y @acme/widget-server"
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS="$json" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$want" "$(_adds)" "HTTP object, stdio object and string entry all added"
    assert_equals "core" "$(_cfg '.mcpServers.j.headers["X-Team"]')" "Object headers injected"

    # shellcheck disable=SC2016
    _use_mutant 's/configure_mcp_from_json_object "\$item_json"/:/' || return
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS="$json" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_not_equals "$want" "$(_adds)" "Mutant (objects not routed) is caught"

    _use_mutant "s/'.headers \/\/ empty'/'.nohdr \/\/ empty'/" || return
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS="$json" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_not_equals "core" "$(_cfg '.mcpServers.j.headers["X-Team"]')" "Mutant (object headers dropped) is caught"
}

test_json_object_rejects_remote_http() {
    _in_lib CLAUDE_MCP_AUTO_AUTH=false -- \
        'configure_mcp_from_json_object "{\"name\":\"e\",\"type\":\"http\",\"url\":\"http://evil.example/\"}"' >/dev/null
    assert_equals "" "$(_adds)" "JSON object with non-localhost http:// is not added"

    # shellcheck disable=SC2016
    _use_mutant 's/elif \[\[ "\$url" =~ .*; then/elif true; then/' || return
    _in_lib CLAUDE_MCP_AUTO_AUTH=false -- \
        'configure_mcp_from_json_object "{\"name\":\"e\",\"type\":\"http\",\"url\":\"http://evil.example/\"}"' >/dev/null
    assert_not_equals "" "$(_adds)" "Mutant (any http:// host) is caught"
}

# JSON-object twin of test_list_http_loopback_lookalike_rejected.
_json_lookalikes() {
    local u
    for u in http://localhost.evil.example/mcp http://127.0.0.1.attacker.net/; do
        _in_lib CLAUDE_MCP_AUTO_AUTH=false U="$u" -- \
            'configure_mcp_from_json_object "{\"name\":\"l\",\"type\":\"http\",\"url\":\"$U\"}"' >/dev/null || true
    done
}

test_json_object_rejects_loopback_lookalike() {
    _json_lookalikes
    assert_equals "" "$(_adds)" "JSON object with loopback-lookalike http:// is not added"

    _use_mutant "$ANCHOR_MUTANT" || return
    _json_lookalikes
    local want="mcp add -s user -t http l http://localhost.evil.example/mcp/"
    want+=";mcp add -s user -t http l http://127.0.0.1.attacker.net/"
    assert_equals "$want" "$(_adds)" "Mutant (no host-boundary anchor) is caught"
}

# CLAUDE_MCP_AUTO_AUTH=false must keep the Anthropic token off a third-party
# HTTP MCP even when a token is available.
test_list_http_auto_auth_opt_out() {
    _in_lib ANTHROPIC_AUTH_TOKEN=tok CLAUDE_MCP_AUTO_AUTH=false -- \
        'configure_mcp_list "api=https://h.example/mcp" T' >/dev/null
    assert_equals "mcp add -s user -t http api https://h.example/mcp/" "$(_adds)" "HTTP entry still added"
    assert_equals "null" "$(_cfg '.mcpServers.api.headers.Authorization')" "Opt-out: no Authorization written"

    # shellcheck disable=SC2016
    _use_mutant '/has_explicit_auth" = "false" \] &&$/{n;s/\[ "\${CLAUDE_MCP_AUTO_AUTH:-true}" != "false" \] &&/true \&\&/}' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok CLAUDE_MCP_AUTO_AUTH=false -- \
        'configure_mcp_list "api=https://h.example/mcp" T' >/dev/null
    assert_not_equals "null" "$(_cfg '.mcpServers.api.headers.Authorization')" "Mutant (opt-out ignored) is caught"
}

# configure_mcp_from_json_object has its own auto-auth branches: one for an
# object with no headers, one for an object whose headers lack Authorization.
test_json_object_auto_auth() {
    local bare='{"name":"j","type":"http","url":"https://j.example/mcp"}'
    local hdrs='{"name":"j","type":"http","url":"https://j.example/mcp","headers":{"X-Team":"core"}}'
    # shellcheck disable=SC2016  # literal reference is the expected value
    local ref='Bearer ${ANTHROPIC_AUTH_TOKEN}'
    _in_lib ANTHROPIC_AUTH_TOKEN=tok OBJ="$bare" -- 'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_equals "$ref" "$(_cfg '.mcpServers.j.headers.Authorization')" "No headers: auto-auth reference injected"

    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
    _in_lib ANTHROPIC_AUTH_TOKEN=tok OBJ="$hdrs" -- 'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_equals "$ref" "$(_cfg '.mcpServers.j.headers.Authorization')" "Headers without Authorization: auto-auth injected"
    assert_equals "core" "$(_cfg '.mcpServers.j.headers["X-Team"]')" "Explicit header kept alongside"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[ "\${CLAUDE_MCP_AUTO_AUTH:-true}" != "false" \] &&$/if false \&\&/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok OBJ="$bare" -- 'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_not_equals "$ref" "$(_cfg '.mcpServers.j.headers.Authorization')" "Mutant (no-headers branch) is caught"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[ "\$has_auth" = "false" \] &&/if false \&\&/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok OBJ="$hdrs" -- 'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_not_equals "$ref" "$(_cfg '.mcpServers.j.headers.Authorization')" "Mutant (headers branch) is caught"
}

# An explicit authorization key (any case) in the object suppresses auto-auth;
# CLAUDE_MCP_AUTO_AUTH=false suppresses it on a header-less object.
test_json_object_auto_auth_suppressed() {
    local own='{"name":"j","type":"http","url":"https://j.example/mcp","headers":{"authorization":"Bearer mine"}}'
    local bare='{"name":"j","type":"http","url":"https://j.example/mcp"}'
    _in_lib ANTHROPIC_AUTH_TOKEN=tok OBJ="$own" -- 'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_equals "Bearer mine" "$(_cfg '.mcpServers.j.headers.authorization')" "Explicit header kept"
    assert_equals "null" "$(_cfg '.mcpServers.j.headers.Authorization')" "Explicit auth: no auto-auth header"

    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
    _in_lib ANTHROPIC_AUTH_TOKEN=tok CLAUDE_MCP_AUTO_AUTH=false OBJ="$bare" -- \
        'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_equals "null" "$(_cfg '.mcpServers.j.headers.Authorization')" "Opt-out: no auto-auth header"

    _use_mutant 's/has_auth=true/has_auth=false/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok OBJ="$own" -- 'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_not_equals "null" "$(_cfg '.mcpServers.j.headers.Authorization')" "Mutant (explicit auth ignored) is caught"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[ "\${CLAUDE_MCP_AUTO_AUTH:-true}" != "false" \] &&$/if true \&\&/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok CLAUDE_MCP_AUTO_AUTH=false OBJ="$bare" -- \
        'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_not_equals "null" "$(_cfg '.mcpServers.j.headers.Authorization')" "Mutant (opt-out ignored) is caught"
}

test_install_default_reports_success() {
    local out want="mcp add -s user -t stdio filesystem -- npx -y @modelcontextprotocol/server-filesystem /workspace"
    out=$(_in_lib -- '_install_default_mcp filesystem; echo "rc=$?"')
    assert_equals "$want" "$(_adds)" "filesystem default adds its fixed args"
    assert_contains "$out" "✓ filesystem added" "Success is reported"

    # shellcheck disable=SC2016
    _use_mutant 's#add_mcp_server "filesystem" .*#: || true#' || return
    out=$(_in_lib -- '_install_default_mcp filesystem')
    assert_not_contains "$out" "✓ filesystem added" "Mutant (no add) is caught"
}

# A failed add is reported but never aborts the caller (claude-setup runs the
# defaults in sequence; one bad server must not stop the rest).
test_install_default_reports_failure() {
    : >"$TEST_TEMP_DIR/add_fails"
    local out
    out=$(_in_lib -- '_install_default_mcp filesystem; echo "rc=$?"')
    assert_contains "$out" "⚠ Failed to add filesystem" "Failure is reported"
    assert_contains "$out" "rc=0" "Failure does not propagate"

    _use_mutant 's#\(server-filesystem /workspace\) || true#\1#' || return
    out=$(_in_lib -- '_install_default_mcp filesystem; echo "rc=$?"')
    assert_not_contains "$out" "rc=0" "Mutant (failure propagates) is caught"
}

test_install_default_figma_no_auto_auth() {
    _in_lib ANTHROPIC_AUTH_TOKEN=tok -- '_install_default_mcp figma-desktop' >/dev/null
    assert_equals "mcp add -s user -t http figma-desktop http://host.docker.internal:3845/mcp" "$(_adds)" \
        "figma-desktop added at its fixed URL"
    assert_equals "" "$(_cfg '.mcpServers["figma-desktop"].headers.Authorization // empty')" \
        "figma-desktop never gets an auto-auth header"

    _use_mutant 's#\("http://host.docker.internal:3845/mcp" || true\)#\1; inject_mcp_auth_header figma-desktop#' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok -- '_install_default_mcp figma-desktop' >/dev/null
    assert_not_equals "" "$(_cfg '.mcpServers["figma-desktop"].headers.Authorization // empty')" \
        "Mutant (figma auto-auth) is caught"
}

# codegraph is only wired up when the binary is on PATH.
test_install_default_codegraph_gated_on_binary() {
    local out
    out=$(_in_lib -- '_install_default_mcp codegraph')
    assert_equals "" "$(_adds)" "codegraph absent: nothing added"
    assert_contains "$out" "codegraph not installed; skipping" "Skip is reported"

    printf '#!/bin/sh\nexit 0\n' >"$TEST_TEMP_DIR/bin/codegraph"
    command chmod +x "$TEST_TEMP_DIR/bin/codegraph"
    : >"$TEST_TEMP_DIR/claude.calls"
    _in_lib -- '_install_default_mcp codegraph' >/dev/null
    assert_equals "$CODEGRAPH_ADD" "$(_adds)" "codegraph present: registry entry added"

    command rm -f "$TEST_TEMP_DIR/bin/codegraph"
    _use_mutant 's/if command -v codegraph >\/dev\/null 2>&1; then/if true; then/' || return
    _in_lib -- '_install_default_mcp codegraph' >/dev/null
    assert_not_equals "" "$(_adds)" "Mutant (no binary gate) is caught"
}

run_test test_auth_header_writes_reference_not_token "Auth header writes the env-var reference, never the token"
run_test test_auth_header_keeps_existing "Auth header leaves an explicit Authorization alone"
run_test test_inject_headers_parses_pipe_list "Header injection parses pipe-delimited pairs"
run_test test_inject_headers_empty_is_noop "Empty header string is a no-op"
run_test test_autodetect_opt_out "Forge auto-detect honours CLAUDE_AUTO_DETECT_MCPS=false"
run_test test_autodetect_missing_registry "Forge auto-detect skips when the registry is missing"

run_test test_list_registry_short_name "configure_mcp_list: registry short name"
run_test test_list_npx_passthrough "configure_mcp_list: unknown package passes through via npx"
run_test test_list_invalid_package_rejected "configure_mcp_list: invalid package name rejected"
run_test test_list_http_entry_headers_and_auto_auth "configure_mcp_list: HTTP entry, headers and auto-auth"
run_test test_list_http_explicit_auth_skips_auto_auth "configure_mcp_list: explicit Authorization skips auto-auth"
run_test test_list_http_invalid_name_rejected "configure_mcp_list: invalid HTTP name rejected"
run_test test_list_http_remote_plain_http_rejected "configure_mcp_list: non-localhost http:// rejected"
run_test test_list_http_loopback_lookalike_rejected "configure_mcp_list: loopback-lookalike http:// rejected"
run_test test_list_json_objects "configure_mcp_list: JSON array objects and strings"
run_test test_json_object_rejects_remote_http "configure_mcp_from_json_object: non-localhost http:// rejected"
run_test test_json_object_rejects_loopback_lookalike "configure_mcp_from_json_object: loopback-lookalike http:// rejected"
run_test test_list_http_auto_auth_opt_out "configure_mcp_list: CLAUDE_MCP_AUTO_AUTH=false suppresses auto-auth"
run_test test_json_object_auto_auth "configure_mcp_from_json_object: auto-auth on HTTP objects"
run_test test_json_object_auto_auth_suppressed "configure_mcp_from_json_object: explicit auth and opt-out suppress auto-auth"
run_test test_install_default_reports_success "_install_default_mcp: reports add success"
run_test test_install_default_reports_failure "_install_default_mcp: reports add failure without aborting"
run_test test_install_default_figma_no_auto_auth "_install_default_mcp: figma-desktop never auto-auths"
run_test test_install_default_codegraph_gated_on_binary "_install_default_mcp: codegraph gated on its binary"

generate_report
