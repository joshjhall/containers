#!/usr/bin/env bash
# Behavioural test: claude-setup's add_mcp_server migrates a credentialed MCP
# configured before #1870 (`-e 'KAGI_API_KEY=${KAGI_API_KEY}'`, which needs the
# secret exported into claude's env) to the with-op-secrets wrapper, and leaves
# current or custom entries alone.
#
# add_mcp_server and _match_mcp_server_in_list are extracted verbatim from
# claude-setup (which runs top-level setup when sourced) and driven against a
# stub `claude` that records calls and serves a canned `mcp list`.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "claude-setup MCP secret migration (#1870)"

SETUP_SRC="$PROJECT_ROOT/lib/features/lib/claude/claude-setup"
REGISTRY_SRC="$PROJECT_ROOT/lib/features/lib/claude/mcp-registry.sh"

setup() {
    TEST_TEMP_DIR="$TEST_SCRATCH_BASE/mcp-migration-$$-$RANDOM"
    command mkdir -p "$TEST_TEMP_DIR/bin"
    FUNCS="$TEST_TEMP_DIR/funcs.sh"
    {
        command sed -n '/^_match_mcp_server_in_list() {$/,/^}$/p' "$SETUP_SRC"
        command sed -n '/^add_mcp_server() {$/,/^}$/p' "$SETUP_SRC"
    } >"$FUNCS"
    # Stub claude: `mcp list` prints $TEST_TEMP_DIR/list; every call is logged.
    {
        printf '#!/bin/bash\n'
        printf 'echo "$*" >>"%s/claude.calls"\n' "$TEST_TEMP_DIR"
        printf '[ "$1 $2" = "mcp list" ] && command cat "%s/list"\n' "$TEST_TEMP_DIR"
        printf '[ "$1 $2" = "mcp add" ] && [ -f "%s/add_fails" ] && { echo boom; exit 1; }\n' "$TEST_TEMP_DIR"
        printf 'exit 0\n'
    } >"$TEST_TEMP_DIR/bin/claude"
    command chmod +x "$TEST_TEMP_DIR/bin/claude"
    : >"$TEST_TEMP_DIR/claude.calls"
}

teardown() {
    command rm -rf "${TEST_TEMP_DIR:-}" 2>/dev/null || true
}

run_test_with_setup() {
    setup
    run_test "$1" "$2"
    teardown
}

# $1 = canned `claude mcp list` output, $2 = funcs file; rest = add_mcp_server
# args. Prints the non-list claude calls, `;`-joined.
_run_add() {
    local list="$1" funcs="$2"
    shift 2
    printf '%s\n' "$list" >"$TEST_TEMP_DIR/list"
    : >"$TEST_TEMP_DIR/claude.calls"
    BASH_ENV='' PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" bash -c '
        . "$1"; . "$2"; shift 2
        add_mcp_server "$@"' _ "$REGISTRY_SRC" "$funcs" "$@" >/dev/null 2>&1 || true
    command grep -v '^mcp list' "$TEST_TEMP_DIR/claude.calls" | command paste -sd';' -
}

test_extraction_applies() {
    assert_file_contains "$FUNCS" "add_mcp_server() {" "add_mcp_server extracted"
    assert_file_contains "$FUNCS" "mcp_registry_entry_is_stale" "migration check present"
}

test_stale_entry_is_readded() {
    local args add_args_array
    args=$(BASH_ENV='' bash -c '. "$1"; mcp_registry_get_add_args kagi' _ "$REGISTRY_SRC")
    eval "add_args_array=($args)"
    assert_equals "mcp remove -s user kagi;mcp add -s user ${add_args_array[*]}" \
        "$(_run_add "kagi: uvx --python 3.13 kagimcp - ✓ Connected" "$FUNCS" kagi "${add_args_array[@]}")" \
        "Pre-#1870 kagi config: removed and re-added with the wrapper"

    # Mutation: drop the migration branch (always "already configured").
    local m="$TEST_TEMP_DIR/mutant.sh"
    command sed -e 's/declare -f mcp_registry_entry_is_stale >\/dev\/null \&\&/false \&\&/' "$FUNCS" >"$m"
    if command cmp -s "$FUNCS" "$m"; then
        assert_equals "" "mutation did not apply" "mutation applies"
        return
    fi
    assert_equals "" \
        "$(_run_add "kagi: uvx --python 3.13 kagimcp - ✓ Connected" "$m" kagi "${add_args_array[@]}")" \
        "Mutant (no migration) is caught: stale config left in place"
}

test_current_entry_untouched() {
    local args add_args_array
    args=$(BASH_ENV='' bash -c '. "$1"; mcp_registry_get_add_args kagi' _ "$REGISTRY_SRC")
    eval "add_args_array=($args)"
    assert_equals "" \
        "$(_run_add "kagi: /usr/local/bin/with-op-secrets KAGI_API_KEY -- uvx --python 3.13 kagimcp - ✓ Connected" \
            "$FUNCS" kagi "${add_args_array[@]}")" \
        "Wrapped kagi config: no remove, no add"
    assert_equals "" \
        "$(_run_add "kagi: /opt/my-kagi - ✓ Connected" "$FUNCS" kagi -t stdio kagi -- /opt/my-kagi)" \
        "Custom server reusing a registry name: untouched"
    # claude-setup always passes the REGISTRY args; a user's own same-named
    # server (different command) must survive that call too.
    assert_equals "" \
        "$(_run_add "kagi: /opt/my-kagi --token-file /x - ✓ Connected" "$FUNCS" kagi "${add_args_array[@]}")" \
        "Custom same-named server vs registry args: untouched"
}

# The github/gitlab auto-detect gate must fire on OP_*_TOKEN_REF alone, since
# shells no longer export the resolved token (#1870). The two DETECTED_* blocks
# are extracted verbatim and driven with a stub add_mcp_server.
_run_gate() {
    local gate="$TEST_TEMP_DIR/gate.sh"
    command sed -n '/^    if \[ "\$DETECTED_GITHUB" = "true" \]; then$/,/^    fi$/p;/^    if \[ "\$DETECTED_GITLAB" = "true" \]; then$/,/^    fi$/p' \
        "$SETUP_SRC" >"$gate"
    env -i BASH_ENV='' PATH=/usr/bin:/bin "$@" bash -c '
        . "$1"
        add_mcp_server() { printf "%s\n" "ADD:$1"; }
        DETECTED_GITHUB=true DETECTED_GITLAB=true
        . "$2"' _ "$REGISTRY_SRC" "$gate" 2>/dev/null |
        command grep '^ADD:' | command paste -sd';' -
}

test_forge_autodetect_gate() {
    assert_equals "ADD:github;ADD:gitlab" \
        "$(_run_gate OP_GITHUB_TOKEN_REF=op://v/gh/token OP_GITLAB_TOKEN_REF=op://v/gl/token)" \
        "OP_*_TOKEN_REF alone enables github + gitlab MCPs"
    assert_equals "ADD:github;ADD:gitlab" \
        "$(_run_gate GITHUB_TOKEN=x GITLAB_TOKEN=y)" \
        "Plain tokens still enable github + gitlab MCPs"
    assert_equals "ADD:github" \
        "$(_run_gate OP_GITHUB_TOKEN_REF=op://v/gh/token)" \
        "Only the forge with a token/ref is added"
    assert_equals "" "$(_run_gate)" "Neither token nor ref: no forge MCP added"
}

# A migration whose re-add fails must say the server is now unconfigured,
# not just "Failed to add" (the legacy entry is already gone).
test_failed_readd_warns() {
    local args add_args_array out
    args=$(BASH_ENV='' bash -c '. "$1"; mcp_registry_get_add_args kagi' _ "$REGISTRY_SRC")
    eval "add_args_array=($args)"
    : >"$TEST_TEMP_DIR/add_fails"
    printf '%s\n' "kagi: uvx --python 3.13 kagimcp - ✓ Connected" >"$TEST_TEMP_DIR/list"
    out=$(BASH_ENV='' PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" bash -c '
        . "$1"; . "$2"; shift 2
        add_mcp_server "$@"' _ "$REGISTRY_SRC" "$FUNCS" kagi "${add_args_array[@]}" 2>&1 || true)
    assert_contains "$out" "is now NOT configured" "Failed migration re-add is reported as unconfigured"
    # A plain (non-migration) add failure must not claim a removal happened.
    out=$(BASH_ENV='' PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" bash -c '
        printf "" >"$3/list"; . "$1"; . "$2"; shift 3
        add_mcp_server "$@"' _ "$REGISTRY_SRC" "$FUNCS" "$TEST_TEMP_DIR" fetch -t stdio fetch -- npx -y x 2>&1 || true)
    assert_contains "$out" "Failed to add fetch" "Plain add failure still reported"
    assert_not_contains "$out" "NOT configured" "Plain add failure does not claim a migration removal"
}

test_missing_entry_added() {
    assert_equals "mcp add -s user -t stdio fetch -- npx -y @modelcontextprotocol/server-fetch" \
        "$(_run_add "" "$FUNCS" fetch -t stdio fetch -- npx -y @modelcontextprotocol/server-fetch)" \
        "Unconfigured server: plain add"
}

run_test_with_setup test_extraction_applies "add_mcp_server extracted from claude-setup"
run_test_with_setup test_stale_entry_is_readded "Stale credentialed entry is re-added (mutation-checked)"
run_test_with_setup test_current_entry_untouched "Current / custom entries untouched"
run_test_with_setup test_missing_entry_added "Missing entry is added"
run_test_with_setup test_failed_readd_warns "Failed migration re-add warns loudly"
run_test_with_setup test_forge_autodetect_gate "Forge MCP auto-detect honours OP_*_TOKEN_REF"

generate_report
