#!/usr/bin/env bash
# Unit tests for claude-trim-lib.sh and the plugin/MCP list loops that use it
#
# These tests guard:
#   - _split_list / _split_mcp_list entry parsing.
#   - the production loops in claude-setup and claude-code-setup.sh that consume
#     them, extracted from the shipped files and run with stubbed handlers.
#   - the lib staying the only trim implementation, sourced and installed where
#     the scripts need it.
#
# Extra skill/agent names going through the same split are covered end to end by
# test_claude_setup_install.sh, which has the template fixtures.

set -euo pipefail

# Source test framework
source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"

# Initialize test framework
init_test_framework

# Test suite
test_suite "claude-trim-lib Tests"

CLAUDE_SETUP="$PROJECT_ROOT/lib/features/lib/claude/claude-setup"
# The one shared _trim (#2008), sourced by the claude libs and scripts.
CLAUDE_TRIM_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-trim-lib.sh"

test_split_list() {
    # shellcheck source=/dev/null
    source "$CLAUDE_TRIM_LIB"
    assert_equals $'a\nb' "$(_split_list ' a , ,b, ')" "trims and drops empty entries"
    assert_equals $'a\nb' "$(_split_list "'a', \"b\"")" "strips quotes around each entry"
    assert_equals $'a\nb' "$(_split_list '" a,b "')" "strips quotes around the whole list"
    assert_equals $'it\'s\nsay"hi"\na\\b' "$(_split_list "it's, say\"hi\" ,a\\b")" \
        "inner quotes, an apostrophe and a backslash survive"
    assert_equals "" "$(_split_list '')" "an empty list yields nothing"
    assert_equals $'a\nb\nc' "$(_split_list $'a,\n  b\nc\n')" "entries after a newline are kept"
    assert_equals $'a\nb' "$(_split_list $'"a,\nb"\n')" "a quoted multi-line list is unwrapped"
    assert_equals $'a\nb\nc' "$(_split_list $'a|\n|b|c' 2>&1)" "a stray | separates names, without a warning"
}

# In an MCP list `|` belongs to its entry, and headers limit it to one line.
test_split_mcp_list() {
    # shellcheck source=/dev/null
    source "$CLAUDE_TRIM_LIB"
    assert_equals $'a\nw=https://x.test/|K: v' "$(_split_mcp_list "'a', w=https://x.test/|K: v")" \
        "a header stays in its entry"
    assert_equals $'a\nb' "$(_split_mcp_list $'"a\nb"')" "without headers a newline separates entries"
    assert_equals 'w=https://x.test/|K: v' "$(_split_mcp_list $'w=https://x.test/|K: v\nb' 2>/dev/null)" \
        "with headers only the first line is used"
}

# Print the production loop over array $2 in file $1, from its mapfile line to
# its `done` — the code that ships, not a mirror of it.
_extract_loop() {
    command awk -v start="mapfile -t $2 " '
        index($0, start) { on = 1 }
        on { print }
        on && /^ *done$/ { exit }' "$1"
}

# Run one extracted loop with its handler stubbed to print each name it gets.
# $1 file, $2 array name, $3 list variable, $4 list value
_run_loop() {
    local loop
    loop=$(_extract_loop "$1" "$2")
    env -u BASH_ENV PATH=/usr/bin:/bin TRIM_LIB="$CLAUDE_TRIM_LIB" LOOP="$loop" \
        "$3=$4" bash -c 'set -euo pipefail
            . "$TRIM_LIB"
            install_plugin() { echo "GOT[$1]"; }
            _install_default_mcp() { echo "GOT[$1]${SHOW_SEEN:+ seen=$2}"; }
            mcp_registry_is_registered() { echo "GOT[$1]"; [ "$1" = "${REGISTERED:-}" ]; }
            mcp_registry_get_package_type() { echo npm; }
            mcp_registry_get_npm_package() { echo "pkg-$1"; }
            log_command() { echo "RUN[${*:2}]"; }
            log_message() { [ -z "${SHOW_LOG:-}" ] || echo "LOG[$1]"; }
            log_warning() { log_message "$1"; }
            eval "$LOOP"
            echo LOOP_DONE' 2>&1
}

# claude-setup runs these loops against hardcoded /etc and /opt paths and the
# build loop only runs during an image build, so each is run extracted (#2008).
test_list_loops_parse_entries() {
    local build="$PROJECT_ROOT/lib/features/claude-code-setup.sh"
    local spec file array var out
    for spec in \
        "$CLAUDE_SETUP CORE_PLUGINS PLUGIN_LIST" \
        "$CLAUDE_SETUP EXTRA_PLUGINS EXTRA_PLUGINS_TO_INSTALL" \
        "$CLAUDE_SETUP DEFAULT_MCP_ITEMS MCP_LIST" \
        "$build EXTRA_MCP_LIST EXTRA_MCPS_TO_INSTALL"; do
        read -r file array var <<<"$spec"
        out=$(_run_loop "$file" "$array" "$var" " 'one' , \"two\",, o'x ")
        assert_equals $'GOT[one]\nGOT[two]\nGOT[o\'x]\nLOOP_DONE' "$out" \
            "$array: padded, quoted and apostrophe entries"
        out=$(_run_loop "$file" "$array" "$var" '"one, two"')
        assert_equals $'GOT[one]\nGOT[two]\nLOOP_DONE' "$out" "$array: whole list quoted"
    done
}

# An HTTP entry can carry a token; the build log gets its name only. The whole
# log is compared, so a loop that stops early fails too (#2026).
test_build_loop_log_hides_headers() {
    local out frag list='web=https://x.test/|Authorization: Bearer s3cret'
    local want_web="LOG[Unknown MCP server 'web' - will be resolved at runtime via npx]"
    local want="$want_web"
    # s3cret and s3cret/plain have the shape of a package name (#2025)
    for frag in 's3cret' 's3cret/plain' 'X-Key:s3cret' 'Bearer s3cret' '|X-Key:s3cret' 's3cret==' \
        'ab+s3cret' 's3cret"' '-s3cret' '_s3cret' 's3cret|X-Other: v'; do
        list+=",$frag"
        want+=$'\n'"LOG[Ignoring an MCP entry that follows one with headers and may be part of a header value (not shown)]"
    done
    list+=",s3cret==https://y.test"
    want+=$'\n'"LOG[Unknown MCP server '(hidden)' - will be resolved at runtime via npx]"
    out=$(SHOW_LOG=1 _run_loop "$PROJECT_ROOT/lib/features/claude-code-setup.sh" EXTRA_MCP_LIST \
        EXTRA_MCPS_TO_INSTALL "$list" | command grep '^LOG')
    assert_equals "$want" "$out" "web is named and no fragment is logged"

    # Without headers before it, a package is still named
    out=$(SHOW_LOG=1 _run_loop "$PROJECT_ROOT/lib/features/claude-code-setup.sh" EXTRA_MCP_LIST \
        EXTRA_MCPS_TO_INSTALL "some-pkg,web=https://x.test/|K: v" | command grep '^LOG')
    assert_contains "$out" "Unknown MCP server 'some-pkg'" "a package before the headers is named"

    # A registered name after headers is still installed, not taken for a tail
    out=$(SHOW_LOG=1 REGISTERED=known _run_loop "$PROJECT_ROOT/lib/features/claude-code-setup.sh" EXTRA_MCP_LIST \
        EXTRA_MCPS_TO_INSTALL "web=https://x.test/|K: v,known" | command grep -E '^(LOG|RUN)')
    assert_equals "$want_web"$'\nRUN[npm install -g --silent pkg-known]' "$out" "a registered name after the headers is installed"
}

# claude-setup passes entries on one at a time, so its loop must say when an
# earlier one had headers (#2025).
test_default_mcp_loop_tracks_headers() {
    local out
    out=$(SHOW_SEEN=1 _run_loop "$CLAUDE_SETUP" DEFAULT_MCP_ITEMS MCP_LIST 'a,w=https://x.test/|K:b,c,d')
    assert_equals $'GOT[a] seen=false\nGOT[w=https://x.test/|K:b] seen=false\nGOT[c] seen=true\nGOT[d] seen=true\nLOOP_DONE' \
        "$out" "every entry after the headers is flagged, none before"
}

# The production MCP loops must use the MCP splitter: the name splitter would
# cut a header off its entry and treat it as a server of its own (#2026).
test_mcp_loops_keep_headers() {
    local entry='web=https://x.test/|X-Key: v' out
    out=$(_run_loop "$CLAUDE_SETUP" DEFAULT_MCP_ITEMS MCP_LIST "a,$entry")
    assert_equals "GOT[a]"$'\n'"GOT[$entry]"$'\n'"LOOP_DONE" "$out" "claude-setup loop"
    out=$(_run_loop "$PROJECT_ROOT/lib/features/claude-code-setup.sh" EXTRA_MCP_LIST \
        EXTRA_MCPS_TO_INSTALL "a,$entry")
    assert_equals "GOT[a]"$'\n'"GOT[$entry]"$'\n'"LOOP_DONE" "$out" "build loop"
}

# The build loop needs the lib sourced before it; the extracted loop above has
# it supplied by the test, so pin the source line separately.
test_build_loop_sources_trim_lib() {
    local before
    before=$(command sed '/mapfile -t EXTRA_MCP_LIST /,$d' "$PROJECT_ROOT/lib/features/claude-code-setup.sh")
    assert_contains "$before" "        source /tmp/build-scripts/features/lib/claude/claude-trim-lib.sh" \
        "claude-code-setup.sh sources claude-trim-lib.sh before the extra-MCP loop"
}

# No `xargs` trim may come back into any claude script, and no lib may grow its
# own private trim again: the one _trim lives in claude-trim-lib.sh (#2008).
test_single_trim_implementation() {
    local lib_dir="$PROJECT_ROOT/lib/features/lib/claude"
    local hits
    # Code only: a `#` before the pipe means it is prose about the old idiom.
    hits=$(command grep -nE '^[^#]*\|[[:space:]]*(command[[:space:]]+|[^[:space:]]*/)?xargs' "$lib_dir"/* \
        "$PROJECT_ROOT/lib/features/claude-code-setup.sh" || true)
    assert_equals "" "$hits" "no claude script trims through xargs"
    local defs
    defs=$(command grep -lE '^_[a-z_]*trim[[:space:]]*\(\)' "$lib_dir"/* || true)
    assert_equals "$lib_dir/claude-trim-lib.sh" "$defs" \
        "only claude-trim-lib.sh defines a trim function"
}

# The libs fail loud without claude-trim-lib.sh beside them, so the image must
# install it next to them; no unit test that sources the source tree would
# notice a dropped install line (#2008).
test_installer_ships_trim_lib() {
    local setup="$PROJECT_ROOT/lib/features/claude-code-setup.sh" lines
    lines=$(command grep -A1 -E '^install -m 644 .*/claude-trim-lib\.sh \\$' "$setup" || true)
    assert_contains "$lines" "/usr/local/lib/claude/claude-trim-lib.sh" \
        "claude-code-setup.sh installs claude-trim-lib.sh into /usr/local/lib/claude"
}

# ============================================================================
# Run all tests
# ============================================================================

run_test test_split_list "trim: _split_list entry parsing"
run_test test_default_mcp_loop_tracks_headers "claude-setup: MCP loop flags entries after headers (#2025)"
run_test test_split_mcp_list "trim: _split_mcp_list keeps headers, first line only (#2026)"
run_test test_list_loops_parse_entries "loops: plugin/MCP loops parse padded and quoted lists (#2008)"
run_test test_build_loop_log_hides_headers "loops: build log omits MCP header values (#2008)"
run_test test_mcp_loops_keep_headers "loops: MCP loops keep headers in their entry (#2026)"
run_test test_build_loop_sources_trim_lib "loops: build loop sources the trim lib first"
run_test test_single_trim_implementation "trim: one shared _trim, no xargs trims in any claude script"
run_test test_installer_ships_trim_lib "trim: claude-code-setup.sh installs claude-trim-lib.sh"

# Generate test report
generate_report
