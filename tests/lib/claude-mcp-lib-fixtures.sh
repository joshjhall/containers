#!/usr/bin/env bash
# Shared harness for the claude-mcp-lib.sh suites (split #2030), all under
# tests/unit/features/lib/claude/: test_claude_mcp_lib.sh (header helpers and
# entry points), test_claude_mcp_autodetect.sh (forge auto-detection) and
# test_claude_mcp_list_splitting.sh (list splitting).
# Sourced only — it lives outside tests/unit/ so the unit runner does not
# execute it as a suite. Callers source tests/framework.sh first (PROJECT_ROOT,
# TEST_SCRATCH_BASE, assert_*).

MCP_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-mcp-lib.sh"
MCP_REGISTRY_SRC="$PROJECT_ROOT/lib/features/lib/claude/mcp-registry.sh"
# The `mcp add` argv the registry produces for codegraph.
# shellcheck disable=SC2034  # used by the sourcing suites
CODEGRAPH_ADD="mcp add -s user -t stdio codegraph -- /usr/local/bin/codegraph serve --mcp"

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
# ANTHROPIC_AUTH_TOKEN_FILE defaults to a scratch path that does not exist, so
# the container's real /dev/shm/anthropic-auth-token never opens the auto-auth
# gate behind a test's back (#1999); a caller's own pair overrides it.
_in_lib() {
    local -a envs=()
    while [ "$1" != "--" ]; do
        envs+=("$1")
        shift
    done
    shift
    command env -i BASH_ENV= HOME="$TEST_TEMP_DIR/home" PATH="$TEST_TEMP_DIR/bin:/usr/bin:/bin" \
        MCP_REGISTRY="$MCP_REGISTRY_SRC" ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/no-token-file" "${envs[@]}" \
        bash -c '. "$1"; shift; eval "$1"' _ "$LIB_UNDER_TEST" "$1"
}

# The stub's `mcp add` calls, `;`-joined (list/remove probes dropped).
_adds() {
    command grep '^mcp add' "$TEST_TEMP_DIR/claude.calls" | command paste -sd';' -
}

# jq query against the scratch ~/.claude.json ("" when it does not exist).
# Leading jq flags (e.g. -c, -cS) may precede the filter.
_cfg() {
    [ -f "$TEST_TEMP_DIR/home/.claude.json" ] || return 0
    command jq -r "$@" "$TEST_TEMP_DIR/home/.claude.json"
}

# Point _in_lib at a sed mutant of a scratch copy of the lib and wipe the
# previous run's calls/config. $2 = trim mutates claude-trim-lib.sh, which the
# lib sources from its own directory (#2008), instead of the lib itself.
# Returns 1 (after failing the test) when sed errors, the expression changes
# nothing, or the mutant no longer parses, so a stale or malformed mutation
# can't pass vacuously (a lib that fails to source would satisfy every
# assert_not_equals below for the wrong reason).
_use_mutant() {
    local trim_src="$PROJECT_ROOT/lib/features/lib/claude/claude-trim-lib.sh"
    local lib="$TEST_TEMP_DIR/mutant-lib.sh" trim="$TEST_TEMP_DIR/claude-trim-lib.sh"
    local src="$MCP_LIB" m="$lib"
    [ "${2:-}" = "trim" ] && src="$trim_src" m="$trim"
    command cp "$MCP_LIB" "$lib"
    command cp "$trim_src" "$trim"
    if ! command sed -e "$1" "$src" >"$m" || command cmp -s "$src" "$m"; then
        assert_equals "" "mutation did not apply: $1" "mutation applies"
        return 1
    fi
    if ! command bash -n "$m" 2>/dev/null; then
        assert_equals "" "mutant does not parse: $1" "mutant is valid bash"
        return 1
    fi
    LIB_UNDER_TEST="$lib"
    : >"$TEST_TEMP_DIR/claude.calls"
    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
}

_config() {
    command cat "$TEST_TEMP_DIR/home/.claude.json"
}

# A mutant assertion on a _cfg value passes vacuously when the mutant run never
# reached `mcp add` (no ~/.claude.json, so _cfg prints ""). Pin that it did, so
# the not-equals proves the mutated line changed the config, not that the run
# died earlier (#1996). $1 is the server name as it appears in the add argv.
_assert_mutant_added() {
    assert_contains "$(_adds)" " $1 " "Mutant run still reached mcp add for $1"
}
