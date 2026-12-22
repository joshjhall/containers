#!/usr/bin/env bash
# Behavioural tests for how claude-mcp-lib.sh splits an MCP list into entries:
# multi-line lists and stray header fragments (#2008), and the tail of a header
# value split at a comma (#2025). Split out of test_claude_mcp_lib.sh (#2030).
# The harness (_in_lib, _adds, _cfg, _use_mutant, ...) lives in
# tests/lib/claude-mcp-lib-fixtures.sh.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "claude-mcp-lib list splitting (#2008, #2025)"

# shellcheck source=tests/lib/claude-mcp-lib-fixtures.sh
source "$PROJECT_ROOT/tests/lib/claude-mcp-lib-fixtures.sh"

# A list from a YAML block scalar spans lines; every entry must be configured,
# as the build loop installs all of them (#2008).
test_configure_list_multiline() {
    local list=$'codegraph\n  web=https://x.test/mcp\n'
    _in_lib MCPS="$list" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_contains "$(_adds)" "codegraph" "the first line's entry is added"
    assert_contains "$(_adds)" "https://x.test/mcp" "the second line's entry is added"

    # shellcheck disable=SC2016  # sed expression, not a shell expansion
    _use_mutant 's/<<<"\$(_mcp_lines_to_commas "\$mcp_list")"/<<<"$mcp_list"/' || return
    _in_lib MCPS="$list" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_contains "$(_adds)" "codegraph" "Mutant (plain read) still adds the first line"
    assert_not_contains "$(_adds)" "https://x.test/mcp" "Mutant (plain read) drops the second line"
}

# With headers in the list a line break is ambiguous (wrapped value or new
# entry?), so only the first line counts: a later line must not leak its value
# into another server's headers, an npx package or the log (#2008).
test_configure_list_multiline_headers() {
    local rest out
    for rest in $'b=https://b.test/|X-Key: s3cret' 's3cret' '|X-Key: s3cret' 'c,d s3cret'; do
        out=$(_in_lib MCPS=$'a=https://a.test/|X-Key: mine\n'"$rest" -- 'configure_mcp_list "$MCPS" T' 2>&1)
        assert_equals '{"X-Key":"mine"}' "$(_cfg -c '.mcpServers.a.headers')" "server a gets only its own header"
        assert_not_contains "$(_config)$(_adds)$out" "s3cret" "the later line's value goes nowhere"
        assert_contains "$out" "must be on one line" "the operator is told"
        command rm -f "$TEST_TEMP_DIR/home/.claude.json"
        : >"$TEST_TEMP_DIR/claude.calls"
    done

    # Headers only on a later line: still a header list, still one line
    out=$(_in_lib MCPS=$'codegraph\nb=https://b.test/|X-Key: s3cret' -- 'configure_mcp_list "$MCPS" T' 2>&1)
    assert_equals "$CODEGRAPH_ADD" "$(_adds)" "only the first line's entry is added"
    assert_contains "$out" "must be on one line" "the operator is told here too"
    assert_not_contains "$(_config)$out" "s3cret" "the later line's header goes nowhere"

    out=$(_in_lib MCPS=$'a=https://a.test/|X-Key: mine\n' -- 'configure_mcp_list "$MCPS" T' 2>&1)
    assert_not_contains "$out" "must be on one line" "a trailing newline alone does not warn"
}

# A stray header fragment must not put its value in the setup log (#2008).
test_configure_list_stray_header_redacted() {
    local out frag n=0 rejected
    # One fragment at a time: each must be rejected, by number, and unprinted.
    for frag in 'X-Key: s3cret' '|X-Key:s3cret' 'Bearer s3cret' 's3cret tail' 's3cret|X-Other: v' \
        's3cret:tail' 's3cret==' 'ab+s3cret' 's3cret"' '-s3cret' '_s3cret' '.s3cret' \
        'X-Url: s3cret=https://y.test' 'Token s3cret=https://y.test' 's3cret+ab=https://y.test' \
        's3cret|X-Url: v=https://y.test' '-s3cret=https://y.test'; do
        n=$((n + 1))
        # shellcheck disable=SC2016
        out=$(_in_lib MCPS="codegraph,$frag" -- 'configure_mcp_list "$MCPS" T')
        rejected=$(command printf '%s\n' "$out" | command grep -c "entry 2 with invalid .*name: '(hidden)'" || true)
        assert_equals "1" "$rejected" "[$frag] is rejected by its position"
        assert_not_contains "$out" "s3cret" "[$frag] is never printed"
    done
    assert_equals "17" "$n" "every fragment ran"

    # A rejected entry that does read as a name is still named.
    # shellcheck disable=SC2016
    out=$(_in_lib MCPS='my.server=https://y.test' -- 'configure_mcp_list "$MCPS" T')
    assert_contains "$out" "Skipping HTTP MCP with invalid name: 'my.server'" "a name-shaped server name is shown"
}

# A comma inside a header value splits it. The rest can look like a package name
# (`def123`, `text/plain`) and must not be printed or given to npx (#2025).
test_configure_list_header_comma_tail() {
    local out tail value json
    # shellcheck disable=SC2016  # snippets for the inner bash
    local run='configure_mcp_list "$MCPS" T'
    # shellcheck disable=SC2016
    local run_default='_install_default_mcp "$MCPS" true'

    for value in 'X-Key:abc,def123' 'Accept:application/json,text/plain' 'X-Key:abc,zz9,def123'; do
        tail="${value##*,}"
        command rm -f "$TEST_TEMP_DIR/home/.claude.json"
        : >"$TEST_TEMP_DIR/claude.calls"
        out=$(_in_lib MCPS="web=https://x.test/|$value" -- "$run" 2>&1)
        assert_equals "mcp add -s user -t http web https://x.test/" "$(_adds)" "[$value] only web is added"
        assert_not_contains "$out" "$tail" "[$value] the tail is not printed"
        assert_not_contains "$out" "zz9" "[$value] nor is a middle part"
        assert_contains "$out" "Skipping MCP entry 2: it follows an entry with headers" "[$value] the operator is told"
    done

    # The entry with the headers is itself refused: its tail still is too
    for value in 'web=http://remote.test/' 'my.server=https://x.test/'; do
        : >"$TEST_TEMP_DIR/claude.calls"
        out=$(_in_lib MCPS="$value|X-Key:abc,def123" -- "$run" 2>&1)
        assert_equals "" "$(_adds)" "[$value] nothing is added"
        assert_not_contains "$out" "def123" "[$value] the tail is not printed"
        assert_contains "$out" "Skipping MCP entry 2: it follows an entry with headers" "[$value] the tail is refused"
    done

    # CLAUDE_MCPS path: one entry per call, the caller passes the state. A
    # leading `[` must not be read as a JSON list there.
    for value in 'def123' '["def123"]'; do
        : >"$TEST_TEMP_DIR/claude.calls"
        out=$(_in_lib MCPS="$value" -- "$run_default" 2>&1)
        assert_equals "" "$(_adds)" "[$value] default path adds nothing"
        assert_not_contains "$out" "def123" "[$value] default path prints nothing of it"
        assert_contains "$out" "Skipping MCP: it follows an entry with headers" "[$value] default path tells the operator"
    done

    # Still accepted: a package before the headers, a short name or URL after
    out=$(_in_lib MCPS='some-pkg,web=https://x.test/|K:v,codegraph,b=https://b.test/,c=http://localhost:1/' -- "$run" 2>&1)
    assert_contains "$(_adds)" "npx -y some-pkg" "a package before the headers is added"
    assert_contains "$(_adds)" "$CODEGRAPH_ADD" "a registered name after them is added"
    assert_contains "$(_adds)" "http b https://b.test/" "a name=url after them is added"
    assert_contains "$(_adds)" "http c http://localhost:1/" "a local http:// name=url after them is added"
    assert_not_contains "$out" "Skipping" "nothing is skipped"

    # The documented way to send a comma
    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
    json='[{"name":"web","type":"http","url":"https://x.test/","headers":{"Accept":"application/json,text/plain"}},"some-pkg"]'
    : >"$TEST_TEMP_DIR/claude.calls"
    _in_lib MCPS="$json" -- "$run" >/dev/null 2>&1
    assert_equals "application/json,text/plain" "$(_cfg '.mcpServers.web.headers.Accept')" "a JSON object keeps the comma"
    assert_contains "$(_adds)" "npx -y some-pkg" "a JSON string is an entry of its own"

    _use_mutant 's/&& headers_seen=true/\&\& :/' || return
    _in_lib MCPS='web=https://x.test/|X-Key:abc,def123' -- "$run" >/dev/null 2>&1
    assert_contains "$(_adds)" "npx -y def123" "Mutant (headers not tracked) is caught"
    # shellcheck disable=SC2016  # sed expression, not a shell expansion
    _use_mutant 's/ "\${2:-false}"$//' || return
    _in_lib MCPS='def123' -- "$run_default" >/dev/null 2>&1
    assert_contains "$(_adds)" "npx -y def123" "Mutant (default path drops the state) is caught"
    _use_mutant 's/ && "$headers_seen" != "true" \]\]/ ]]/' || return
    _in_lib MCPS='["def123"]' -- "$run_default" >/dev/null 2>&1
    assert_contains "$(_adds)" "npx -y def123" "Mutant (JSON list after headers) is caught"
}

# claude-setup hands CLAUDE_MCPS to _install_default_mcp one entry at a time, so
# a number counted per call would report every entry as the first.
test_default_path_rejection_is_not_numbered() {
    local out
    # shellcheck disable=SC2016
    out=$(_in_lib MCPS='pkg-a,pkg-b,bad$x' -- '
        mapfile -t items < <(_split_mcp_list "$MCPS")
        for item in "${items[@]}"; do _install_default_mcp "$item"; done')
    assert_contains "$out" "Passthrough: pkg-b" "The entries before the bad one are installed"
    assert_contains "$out" "Skipping MCP with invalid package name: '(hidden)'" "The bad entry is reported"
    assert_not_contains "$out" "entry 1" "It is not reported as entry 1"
}

run_test test_configure_list_multiline "configure_mcp_list: a multi-line list keeps every entry (#2008)"
run_test test_configure_list_multiline_headers "configure_mcp_list: header lists use the first line only (#2008)"
run_test test_configure_list_stray_header_redacted "configure_mcp_list: stray header values stay out of the log (#2008)"
run_test test_configure_list_header_comma_tail "configure_mcp_list: the tail of a header value split at a comma is refused (#2025)"
run_test test_default_path_rejection_is_not_numbered "default MCP path: a rejected entry gets no misleading number (#2008)"

generate_report
