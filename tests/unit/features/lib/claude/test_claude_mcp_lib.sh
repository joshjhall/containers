#!/usr/bin/env bash
# Behavioural tests for claude-mcp-lib.sh (split out of claude-setup in #1894):
# the HTTP-MCP header helpers, forge auto-detection (opt-out, remote detection
# and token gating, #1997), and the main entry points configure_mcp_list /
# configure_mcp_from_json_object / _install_default_mcp (#1980).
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

# A segment without a colon is skipped (with a warning that does not echo it,
# since it may be a mistyped `Authorization Bearer <token>`); the good segment
# after it is still written. Without the guard both `%%:*` and `#*:` return the
# whole segment, writing `"NoColon": "NoColon"`.
test_inject_headers_skips_segment_without_colon() {
    local out
    out=$(_in_lib -- 'inject_mcp_headers srv "NoColon | X-A: b"')
    assert_equals '{"X-A":"b"}' "$(_cfg -c '.mcpServers.srv.headers')" "No-colon segment skipped, X-A written"
    assert_contains "$out" "Skipping malformed header for srv (no colon)" "Skip is reported"
    assert_not_contains "$out" "NoColon" "Malformed segment is not echoed to the log"

    # shellcheck disable=SC2016  # sed expression, not a shell expansion
    _use_mutant 's/if \[\[ "\$header_pair" != \*:\* \]\]; then/if false; then/' || return
    _in_lib -- 'inject_mcp_headers srv "NoColon | X-A: b"' >/dev/null
    assert_equals '{"NoColon":"NoColon","X-A":"b"}' "$(_cfg -c '.mcpServers.srv.headers')" \
        "Mutant (no colon guard) is caught"
}

test_inject_headers_skips_empty_key() {
    _in_lib -- 'inject_mcp_headers srv " : v | X-A: b"' >/dev/null
    assert_equals '{"X-A":"b"}' "$(_cfg -c '.mcpServers.srv.headers')" "Empty-key segment skipped, X-A written"

    # shellcheck disable=SC2016
    _use_mutant 's/\[ -z "\$header_key" \] && continue/:/' || return
    _in_lib -- 'inject_mcp_headers srv " : v | X-A: b"' >/dev/null
    assert_equals '{"":"v","X-A":"b"}' "$(_cfg -c '.mcpServers.srv.headers')" "Mutant (empty key kept) is caught"
}

# An empty value is legal HTTP and is written as "" rather than dropped.
test_inject_headers_keeps_empty_value() {
    _in_lib -- 'inject_mcp_headers srv "X-E: | X-A: b"' >/dev/null
    assert_equals '{"X-E":"","X-A":"b"}' "$(_cfg -c '.mcpServers.srv.headers')" "Empty value written as \"\""

    # shellcheck disable=SC2016
    _use_mutant 's/\[ -z "\$header_key" \] && continue/& ; [ -z "$header_value" ] \&\& continue/' || return
    _in_lib -- 'inject_mcp_headers srv "X-E: | X-A: b"' >/dev/null
    assert_equals '{"X-A":"b"}' "$(_cfg -c '.mcpServers.srv.headers')" "Mutant (empty value dropped) is caught"
}

# Injection merges: other servers, other fields of this server, and its
# existing headers all survive; a repeated key is overwritten in place.
test_inject_headers_merges_into_existing() {
    local seed='{"k":1,"mcpServers":{"other":{"type":"stdio"},"srv":{"type":"http","url":"https://h/","headers":{"X-Old":"keep","X-Dup":"old"}}}}'
    local want='{"k":1,"mcpServers":{"other":{"type":"stdio"},"srv":{"headers":{"X-Dup":"new","X-New":"n","X-Old":"keep"},"type":"http","url":"https://h/"}}}'
    printf '%s\n' "$seed" >"$TEST_TEMP_DIR/home/.claude.json"
    _in_lib -- 'inject_mcp_headers srv "X-New: n | X-Dup: new"' >/dev/null
    assert_equals "$want" "$(_cfg -cS '.')" "Headers merged; existing config preserved"

    # shellcheck disable=SC2016
    _use_mutant 's/\.headers\[\$key\] = \$val/.headers = {($key): $val}/' || return
    printf '%s\n' "$seed" >"$TEST_TEMP_DIR/home/.claude.json"
    _in_lib -- 'inject_mcp_headers srv "X-New: n | X-Dup: new"' >/dev/null
    assert_equals '{"X-Dup":"new"}' "$(_cfg -c '.mcpServers.srv.headers')" "Mutant (headers replaced, not merged) is caught"
}

# Quotes, backslashes and internal runs of spaces reach jq byte-for-byte; only
# the outer whitespace is trimmed. The old `echo | xargs` trim stripped quotes,
# ate backslashes, collapsed spaces, and blanked a value with an apostrophe.
test_inject_headers_preserves_quotes_and_backslashes() {
    local hdrs='X-Q: say "hi" | X-B: a\b\\c | X-S: it'"'"'s | X-W:   a   b   '
    local want='{"X-Q":"say \"hi\"","X-B":"a\\b\\\\c","X-S":"it'"'"'s","X-W":"a   b"}'
    local out
    out=$(_in_lib HDRS="$hdrs" -- 'inject_mcp_headers srv "$HDRS"' 2>&1)
    assert_equals "$want" "$(_cfg -c '.mcpServers.srv.headers')" "Values round-trip through jq unchanged"
    assert_equals "" "$out" "No warnings or xargs errors"

    # shellcheck disable=SC2016
    _use_mutant 's/header_value=\$(_trim "\$header_value")/header_value=$(echo "$header_value" | xargs)/' || return
    _in_lib HDRS="$hdrs" -- 'inject_mcp_headers srv "$HDRS"' >/dev/null 2>&1
    assert_not_equals "$want" "$(_cfg -c '.mcpServers.srv.headers')" "Mutant (xargs trim) is caught"
    assert_equals "say hi" "$(_cfg -r '.mcpServers.srv.headers["X-Q"]')" "Mutant ran and mangled the quoted value"
}

# Empty segments from a trailing or doubled pipe are skipped silently (not
# reported as "no colon"), and tabs trim like spaces.
test_inject_headers_blank_segments_and_tabs() {
    local out
    out=$(_in_lib HDRS=$'X-A: b ||  | \tX-T:\tv\t | ' -- 'inject_mcp_headers srv "$HDRS"' 2>&1)
    assert_equals '{"X-A":"b","X-T":"v"}' "$(_cfg -c '.mcpServers.srv.headers')" "Blank segments skipped, tabs trimmed"
    assert_equals "" "$out" "Blank segments produce no warning"

    # shellcheck disable=SC2016
    _use_mutant 's/^        \[ -z "\$header_pair" \] && continue$/        :/' || return
    out=$(_in_lib HDRS=$'X-A: b ||  | \tX-T:\tv\t | ' -- 'inject_mcp_headers srv "$HDRS"' 2>&1)
    assert_contains "$out" "(no colon)" "Mutant (blank-segment skip removed) is caught"
}

# Whitespace between a key and its colon is trimmed off the key: `X-K : v` must
# not write the header name "X-K ", which is not a valid HTTP field name.
test_inject_headers_trims_key_before_colon() {
    _in_lib HDRS=$'X-K \t: v' -- 'inject_mcp_headers srv "$HDRS"' >/dev/null
    assert_equals '{"X-K":"v"}' "$(_cfg -c '.mcpServers.srv.headers')" "Key trimmed before the colon"

    # shellcheck disable=SC2016
    _use_mutant 's/header_key=\$(_trim "\$header_key")/:/' || return
    _in_lib HDRS=$'X-K \t: v' -- 'inject_mcp_headers srv "$HDRS"' >/dev/null
    assert_equals '{"X-K \t":"v"}' "$(_cfg -c '.mcpServers.srv.headers')" "Mutant (no key trim) is caught"
}

# A value wrapped in one matching pair of quotes is still written literally
# (#2007), but warns, naming the key and server and never the value, which may
# be a secret (#2009). Inner, lone or mismatched quotes do not warn; a bare
# `""` is a wrapped empty value and does, a single `"` is too short to wrap.
test_inject_headers_warns_on_quote_wrapped_value() {
    local hdrs='Authorization: "Bearer s3cr3t" | X-S: '"'"'tok3n'"'"' | X-Q: say "hi" | X-L: "x | X-M: "y'"'"' | X-E: "" | X-1: "'
    local want='{"Authorization":"\"Bearer s3cr3t\"","X-S":"'"'"'tok3n'"'"'","X-Q":"say \"hi\"","X-L":"\"x","X-M":"\"y'"'"'","X-E":"\"\"","X-1":"\""}'
    local out
    out=$(_in_lib HDRS="$hdrs" -- 'inject_mcp_headers srv "$HDRS"' 2>&1)
    assert_equals "$want" "$(_cfg -c '.mcpServers.srv.headers')" "Quote-wrapped values still written literally"
    assert_equals "    ⚠ Header Authorization for srv is wrapped in quotes; they are sent literally
    ⚠ Header X-S for srv is wrapped in quotes; they are sent literally
    ⚠ Header X-E for srv is wrapped in quotes; they are sent literally" "$out" \
        "Exactly the three wrapped values warn, by key and server"
    assert_not_contains "$out" "s3cr3t" "Warning does not echo a double-quoted value"
    assert_not_contains "$out" "tok3n" "Warning does not echo a single-quoted value"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[ "\$(_unquote "\$header_value")" != "\$header_value" \]; then/if false; then/' || return
    out=$(_in_lib HDRS="$hdrs" -- 'inject_mcp_headers srv "$HDRS"' 2>&1)
    assert_equals "$want" "$(_cfg -c '.mcpServers.srv.headers')" "Mutant ran and wrote the headers"
    assert_equals "" "$out" "Mutant (warning removed) is caught"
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
# autodetect_forge_mcps positive path (#1997): real remote detection, token
# gating and registry args over scratch git repos. The lib scans a hardcoded
# /workspace, so the snippet shadows `find` with a function that rewrites that
# one root to $WS and passes everything else through; a mutant that scans a
# different root therefore finds nothing.
# ----------------------------------------------------------------------------

GH_ADD="mcp add -s user -t stdio github -- /usr/local/bin/with-op-secrets GITHUB_PERSONAL_ACCESS_TOKEN=GITHUB_TOKEN -- npx -y @modelcontextprotocol/server-github"
GL_ADD="mcp add -s user -t stdio gitlab -- /usr/local/bin/with-op-secrets GITLAB_PERSONAL_ACCESS_TOKEN=GITLAB_TOKEN -- npx -y @modelcontextprotocol/server-gitlab"
# shellcheck disable=SC2016  # expanded inside the _in_lib snippet
AUTODETECT='find() { if [ "$1" = /workspace ]; then shift; set -- "$WS" "$@"; fi; command find "$@"; }; autodetect_forge_mcps'

# git with a clean env, so a GIT_DIR leaked by a hook can't redirect it.
_git() {
    command env -i HOME="$TEST_TEMP_DIR/home" PATH=/usr/bin:/bin git "$@"
}

# _ws_repo <path under $WS> <origin url>
_ws_repo() {
    local d="$TEST_TEMP_DIR/ws/$1"
    command mkdir -p "$d"
    _git -C "$d" init -q
    _git -C "$d" remote add origin "$2"
}

# A github.com repo plus a self-hosted GitLab repo nested at the scan's
# -maxdepth 4 limit (ws/group/sub/proj/.git), so the `gitlab\.` alternative
# is exercised; test_autodetect_depth_bound pins the limit itself.
_forge_repos() {
    _ws_repo app "git@github.com:acme/app.git"
    _ws_repo group/sub/proj "https://gitlab.example.org/group/sub/proj.git"
}

_autodetect() {
    _in_lib WS="$TEST_TEMP_DIR/ws" "$@" -- "$AUTODETECT"
}

test_autodetect_adds_both_forges_with_tokens() {
    _forge_repos
    _autodetect GITHUB_TOKEN=gh-x GITLAB_TOKEN=gl-y >/dev/null
    assert_equals "$GH_ADD;$GL_ADD" "$(_adds)" "github + self-hosted gitlab remotes with tokens add both registry MCPs"

    _use_mutant 's/^                DETECTED_GITHUB=true$/                :/' || return
    _autodetect GITHUB_TOKEN=gh-x GITLAB_TOKEN=gl-y >/dev/null
    assert_equals "$GL_ADD" "$(_adds)" "Mutant (github remote never detected) is caught"

    # shellcheck disable=SC2016
    _use_mutant 's/gitlab\\.com|gitlab\\./gitlab\\.com/' || return
    _autodetect GITHUB_TOKEN=gh-x GITLAB_TOKEN=gl-y >/dev/null
    assert_equals "$GH_ADD" "$(_adds)" "Mutant (self-hosted gitlab not matched) is caught"
}

test_autodetect_no_tokens_adds_nothing() {
    _forge_repos
    local out
    out=$(_autodetect)
    assert_equals "" "$(_adds)" "Detected forges without tokens add no MCP"
    assert_contains "$out" "GitHub remote but GITHUB_TOKEN not set" "github skip is reported"
    assert_contains "$out" "GitLab remote but GITLAB_TOKEN not set" "gitlab skip is reported"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[ -n "\${GITHUB_TOKEN:-}" \] || \[ -n "\${OP_GITHUB_TOKEN_REF:-}" \]; then/if true; then/' || return
    _autodetect >/dev/null
    assert_equals "$GH_ADD" "$(_adds)" "Mutant (github token gate removed) is caught"
}

test_autodetect_gates_each_forge_on_its_own_token() {
    _forge_repos
    _autodetect GITHUB_TOKEN=gh-x >/dev/null
    assert_equals "$GH_ADD" "$(_adds)" "Only GITHUB_TOKEN set: github added, gitlab skipped"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[ -n "\${GITLAB_TOKEN:-}" \] || \[ -n "\${OP_GITLAB_TOKEN_REF:-}" \]; then/if true; then/' || return
    _autodetect GITHUB_TOKEN=gh-x >/dev/null
    assert_equals "$GH_ADD;$GL_ADD" "$(_adds)" "Mutant (gitlab token gate removed) is caught"
}

# Shells no longer export resolved tokens (#1870), so an OP_*_TOKEN_REF alone
# must open each forge's gate.
test_autodetect_op_refs_open_the_gate() {
    _forge_repos
    _autodetect OP_GITHUB_TOKEN_REF=op://v/gh/token OP_GITLAB_TOKEN_REF=op://v/gl/token >/dev/null
    assert_equals "$GH_ADD;$GL_ADD" "$(_adds)" "OP_*_TOKEN_REF alone adds both registry MCPs"

    # shellcheck disable=SC2016
    _use_mutant 's/ || \[ -n "\${OP_GITHUB_TOKEN_REF:-}" \]//' || return
    _autodetect OP_GITHUB_TOKEN_REF=op://v/gh/token OP_GITLAB_TOKEN_REF=op://v/gl/token >/dev/null
    assert_equals "$GL_ADD" "$(_adds)" "Mutant (OP_GITHUB_TOKEN_REF branch dropped) is caught"
}

# The scan reaches ws/a/b/c/.git (depth 4) but not ws/x/y/z/w/.git (depth 5).
test_autodetect_depth_bound() {
    _ws_repo a/b/c "git@github.com:acme/at-limit.git"
    _ws_repo x/y/z/w "https://gitlab.com/acme/too-deep.git"
    _autodetect GITHUB_TOKEN=gh-x GITLAB_TOKEN=gl-y >/dev/null
    assert_equals "$GH_ADD" "$(_adds)" "Repo at depth 4 detected, repo at depth 5 ignored"

    # An empty add list is also what a run that died early leaves, so pin
    # that the mutant ran to completion.
    local out
    _use_mutant 's/find \/workspace -maxdepth 4 /find \/workspace -maxdepth 3 /' || return
    out=$(_in_lib WS="$TEST_TEMP_DIR/ws" GITHUB_TOKEN=gh-x GITLAB_TOKEN=gl-y -- "$AUTODETECT; echo rc=\$?")
    assert_contains "$out" "rc=0" "Mutant (depth narrowed to 3) ran to completion"
    assert_equals "" "$(_adds)" "Mutant (depth narrowed to 3) is caught"

    _use_mutant 's/find \/workspace -maxdepth 4 /find \/workspace -maxdepth 5 /' || return
    _autodetect GITHUB_TOKEN=gh-x GITLAB_TOKEN=gl-y >/dev/null
    assert_equals "$GH_ADD;$GL_ADD" "$(_adds)" "Mutant (depth widened to 5) is caught"
}

test_autodetect_ignores_non_forge_remote() {
    _ws_repo app "git@bitbucket.org:acme/app.git"
    _autodetect GITHUB_TOKEN=gh-x GITLAB_TOKEN=gl-y >/dev/null
    assert_equals "" "$(_adds)" "A non-forge remote adds no MCP even with tokens set"

    # shellcheck disable=SC2016
    _use_mutant "s/grep -qi 'github\\\\.com'/grep -qi 'bucket'/" || return
    _autodetect GITHUB_TOKEN=gh-x GITLAB_TOKEN=gl-y >/dev/null
    assert_equals "$GH_ADD" "$(_adds)" "Mutant (github matcher widened) is caught"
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
    assert_equals "mcp add -s user -t http api https://h.example/mcp" "$(_adds)" "Mutant (no trailing slash) is caught"

    # shellcheck disable=SC2016
    _use_mutant 's/inject_mcp_headers "\$http_name" "\$http_headers_str"/:/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    _assert_mutant_added api
    assert_not_equals "v1" "$(_cfg '.mcpServers.api.headers["X-Key"]')" "Mutant (no header injection) is caught"

    # shellcheck disable=SC2016
    _use_mutant 's/inject_mcp_auth_header "\$http_name"/:/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    _assert_mutant_added api
    # Positive anchor: the run got past header injection, so a missing
    # Authorization is the skipped auth line, not an early exit.
    assert_equals "v1" "$(_cfg '.mcpServers.api.headers["X-Key"]')" "Mutant run still injected X-Key"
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
    _assert_mutant_added api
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

# The CSV path trims each entry before splitting out its headers, so that trim
# must not interpret quotes either: xargs stripped them, ate backslashes, and
# on an apostrophe failed outright and dropped the whole server (#1996).
test_list_http_headers_keep_quotes() {
    local entry='api=https://h.example/mcp|X-Q: say "hi"|X-B: a\b|X-S: it'"'"'s'
    local want='{"X-Q":"say \"hi\"","X-B":"a\\b","X-S":"it'"'"'s"}'
    _in_lib CLAUDE_MCP_AUTO_AUTH=false ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null 2>&1
    assert_equals "mcp add -s user -t http api https://h.example/mcp/" "$(_adds)" "Entry with quoted header values added"
    assert_equals "$want" "$(_cfg -c '.mcpServers.api.headers')" "Header values keep quotes and backslashes"

    # The mutant entry has no apostrophe, so xargs succeeds and the add happens.
    # shellcheck disable=SC2016
    _use_mutant 's/mcp_entry=\$(_trim .*$/mcp_entry=$(echo "$mcp_entry" | xargs)/' || return
    _in_lib CLAUDE_MCP_AUTO_AUTH=false ENTRY='api=https://h.example/mcp|X-Q: say "hi"' -- \
        'configure_mcp_list "$ENTRY" T' >/dev/null 2>&1
    _assert_mutant_added api
    assert_equals "say hi" "$(_cfg -r '.mcpServers.api.headers["X-Q"]')" "Mutant (xargs entry trim) is caught"
}

# Through the real CLAUDE_EXTRA_MCPS path, list- and entry-level unquoting run
# before the header split (#2010); a quote-wrapped header value must still warn
# exactly once, without the value, and be written literally (#2009). Covers a
# bare entry, a single-quoted list, and a double-quoted list whose inner quotes
# make the list unquote back off so the entry unquote strips the outer pair.
test_list_http_quote_wrapped_header_warns_once() {
    local entry out
    for entry in 'api=https://h.example/mcp|Authorization: "Bearer s3cr3t"' \
        "'api=https://h.example/mcp|Authorization: \"Bearer s3cr3t\"'" \
        '"api=https://h.example/mcp|Authorization: "Bearer s3cr3t""'; do
        : >"$TEST_TEMP_DIR/claude.calls"
        command rm -f "$TEST_TEMP_DIR/home/.claude.json"
        out=$(_in_lib CLAUDE_MCP_AUTO_AUTH=false ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' 2>&1)
        assert_equals "mcp add -s user -t http api https://h.example/mcp/" "$(_adds)" "Added: $entry"
        assert_equals '"Bearer s3cr3t"' "$(_cfg -r '.mcpServers.api.headers.Authorization')" "Value literal: $entry"
        assert_equals "    ⚠ Header Authorization for api is wrapped in quotes; they are sent literally" \
            "$(command grep -F '⚠ Header' <<<"$out")" "Warns exactly once: $entry"
        assert_not_contains "$out" "s3cr3t" "Value not echoed: $entry"
    done
}

# Spaces and tabs around comma-separated entries are trimmed before the
# name/URL split, so neither leaks into the server name.
test_list_trims_entry_whitespace() {
    local want="mcp add -s user -t http a https://a.example/;mcp add -s user -t http b https://b.example/"
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS=$'  a=https://a.example/ ,\tb=https://b.example/\t' -- \
        'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$want" "$(_adds)" "Entries trimmed of surrounding spaces and tabs"

    # shellcheck disable=SC2016
    _use_mutant 's/mcp_entry=\$(_trim .*$/:/' || return
    local out
    out=$(_in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS=$'  a=https://a.example/ ,\tb=https://b.example/\t' -- \
        'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Mutant (no entry trim): untrimmed names are never added"
    assert_contains "$out" "Skipping HTTP MCP entry 1 with invalid name: '(hidden)'" "Mutant ran and rejected the untrimmed name"
}

# One pair of quotes wrapping a whole entry is dropped (env files passed through
# `docker run --env-file` keep them literally); xargs used to do this.
test_list_unquotes_wrapped_entry() {
    _in_lib MCPS="'codegraph', \"codegraph\"" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$CODEGRAPH_ADD;$CODEGRAPH_ADD" "$(_adds)" "Single- and double-quoted names resolve via the registry"

    # Only a MATCHING pair is dropped: a mismatched pair and a lone quote stay
    # as typed, so the package-name check rejects them.
    local out
    : >"$TEST_TEMP_DIR/claude.calls"
    # (Lone quote first: the value must not read as one wrapped list, #2010.)
    out=$(_in_lib MCPS="', 'codegraph\"" -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Mismatched pair and lone quote are not unquoted"
    assert_contains "$out" "entry 1 with invalid package name: '(hidden)'" "Lone quote is rejected by the name check"
    assert_contains "$out" "entry 2 with invalid package name: '(hidden)'" "Mismatched pair is rejected by the name check"
    # The log hides both, so pin that they are kept as typed at the source.
    # shellcheck disable=SC2016
    out=$(_in_lib A="'" B="'codegraph\"" -- 'echo "[$(_unquote "$A")][$(_unquote "$B")]"')
    assert_equals "[']['codegraph\"]" "$out" "Lone quote and mismatched pair are kept as typed"

    # shellcheck disable=SC2016
    _use_mutant 's/"\$(_unquote "\$(_trim "\$mcp_entry")")"/"$mcp_entry"/' || return
    out=$(_in_lib MCPS="'codegraph', \"codegraph\"" -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Mutant (quotes kept): quoted names rejected"
    assert_contains "$out" "entry 2 with invalid package name: '(hidden)'" "Mutant ran and rejected the quoted name"

    # A pattern that strips on the opening quote alone unquotes a mismatched pair.
    _use_mutant "s/\\\\') s=/) s=/" trim || return
    _in_lib MCPS="'codegraph\"" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$CODEGRAPH_ADD" "$(_adds)" "Mutant (pair not required to match) is caught"
}

# Quotes wrapping the WHOLE list (`CLAUDE_MCPS="a,b"` in an env file) are
# dropped before the comma split, or each half keeps a lone quote (#2010).
# Per-entry quoting (`'a','b'`) repeats the quote inside, so it is not treated
# as one wrapped list and still resolves through the per-entry unquote.
test_list_unquotes_whole_list() {
    _in_lib MCPS='"codegraph,codegraph"' -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$CODEGRAPH_ADD;$CODEGRAPH_ADD" "$(_adds)" "Double-quoted whole list resolves both entries"

    : >"$TEST_TEMP_DIR/claude.calls"
    _in_lib MCPS="  'codegraph , codegraph'  " -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$CODEGRAPH_ADD;$CODEGRAPH_ADD" "$(_adds)" "Padded single-quoted whole list resolves both entries"

    : >"$TEST_TEMP_DIR/claude.calls"
    _in_lib MCPS='" codegraph,codegraph "' -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$CODEGRAPH_ADD;$CODEGRAPH_ADD" "$(_adds)" "Whole list padded inside its quotes resolves both entries"

    : >"$TEST_TEMP_DIR/claude.calls"
    _in_lib MCPS="'codegraph','codegraph'" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$CODEGRAPH_ADD;$CODEGRAPH_ADD" "$(_adds)" "Per-entry quoting with matching ends still resolves"

    # Outer quotes of the other kind wrap per-entry quoting: both layers go.
    : >"$TEST_TEMP_DIR/claude.calls"
    _in_lib MCPS="\"'codegraph','codegraph'\"" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$CODEGRAPH_ADD;$CODEGRAPH_ADD" "$(_adds)" "Double quotes around per-entry single quotes resolve"

    # An inner quote of the other kind does not block the outer strip.
    : >"$TEST_TEMP_DIR/claude.calls"
    _in_lib MCPS="\"codegraph,'codegraph'\"" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$CODEGRAPH_ADD;$CODEGRAPH_ADD" "$(_adds)" "Outer pair stripped despite an inner quote of the other kind"

    # An empty wrapped value is an empty list: no output, nothing added.
    local out
    : >"$TEST_TEMP_DIR/claude.calls"
    out=$(_in_lib MCPS='""' -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$out" "Empty wrapped list is a silent no-op"
    assert_equals "" "$(_adds)" "Empty wrapped list adds nothing"

    # A lone leading quote has no pair to strip and reaches the name check.
    : >"$TEST_TEMP_DIR/claude.calls"
    out=$(_in_lib MCPS="'codegraph" -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Lone leading quote is not unquoted"
    assert_contains "$out" "Skipping MCP with invalid package name: '(hidden)'" "Lone leading quote is rejected by the name check"

    # Mismatched outer quotes are not a wrapping pair: the value is split as typed.
    : >"$TEST_TEMP_DIR/claude.calls"
    out=$(_in_lib MCPS="\"codegraph,codegraph'" -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Mismatched outer quotes are not stripped"
    assert_contains "$out" "entry 2 with invalid package name: '(hidden)'" "Both halves of a mismatched outer pair are rejected"

    # shellcheck disable=SC2016  # sed expression, not a shell expansion
    _use_mutant 's/mcp_list=\$(_unquote_list "\$1")/mcp_list="$1"/' || return
    out=$(_in_lib MCPS='"codegraph,codegraph"' -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Mutant (whole-list quotes kept): no entry resolves"
    assert_contains "$out" "entry 2 with invalid package name: '(hidden)'" "Mutant ran and rejected the half-quoted entries"
    out=$(_in_lib MCPS='""' -- 'configure_mcp_list "$MCPS" T')
    assert_contains "$out" "Configuring T..." "Mutant (quotes kept): empty wrapped list is no longer a no-op"

    # Without the inner-quote guard, `'a','b'` loses its outer pair and both
    # halves are left with a lone quote.
    # shellcheck disable=SC2016
    _use_mutant 's/ && \[\[ "\$inner" != \*"\${s:0:1}"\* \]\]//' trim || return
    out=$(_in_lib MCPS="'codegraph','codegraph'" -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Mutant (no inner-quote guard): per-entry quoting breaks"
    assert_contains "$out" "entry 2 with invalid package name: '(hidden)'" "Mutant ran and stripped the per-entry pair"

    # A guard that refuses on ANY inner quote breaks the other-kind case.
    # shellcheck disable=SC2016
    _use_mutant 's/\*"\${s:0:1}"\*/*[\\"\\'"'"']*/' trim || return
    out=$(_in_lib MCPS="\"codegraph,'codegraph'\"" -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Mutant (guard matches either quote kind) is caught"
    assert_contains "$out" "entry 1 with invalid package name: '(hidden)'" "Mutant ran and left the outer pair"
}

# A JSON array quoted as a whole (`'[...]'`) starts with a quote, not `[`, so
# it is only detected as JSON once the wrapping quotes are gone (#2010).
test_list_single_quoted_json_array() {
    local json="'"'[{"name":"s","command":"uvx","args":["pkg","--flag"]},"@acme/widget-server"]'"'"
    local want="mcp add -s user -t stdio s -- uvx pkg --flag"
    want+=";mcp add -s user -t stdio widget-server -- npx -y @acme/widget-server"
    _in_lib MCPS="$json" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$want" "$(_adds)" "Single-quoted JSON array is detected and parsed"

    # Padding inside the quotes must go too, or the value starts with a space,
    # not `[`. A comma list can't show this: its entries are trimmed again (#2015).
    local padded="' ${json:1:${#json}-2} '"
    : >"$TEST_TEMP_DIR/claude.calls"
    _in_lib MCPS="$padded" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    assert_equals "$want" "$(_adds)" "JSON array padded inside its quotes is detected and parsed"

    local out
    # shellcheck disable=SC2016
    _use_mutant 's/mcp_list=\$(_unquote_list "\$1")/mcp_list="$1"/' || return
    out=$(_in_lib MCPS="$json" -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Mutant (quotes kept): JSON not detected, nothing added"
    assert_contains "$out" "invalid package name: '(hidden)'" "Mutant ran and comma-split the JSON as CSV"

    # shellcheck disable=SC2016
    _use_mutant 's/^        _trim "\$inner"$/        command printf "%s" "$inner"/' trim || return
    out=$(_in_lib MCPS="$padded" -- 'configure_mcp_list "$MCPS" T')
    assert_equals "" "$(_adds)" "Mutant (inner padding kept): JSON not detected, nothing added"
    assert_contains "$out" "invalid package name: '(hidden)'" "Mutant ran and comma-split the padded JSON as CSV"
}

# `url | Hdr: v` — the URL segment is trimmed before the trailing-slash
# normalization, or it would become `url /`.
test_list_http_url_trimmed_before_pipe() {
    _in_lib CLAUDE_MCP_AUTO_AUTH=false -- 'configure_mcp_list "api=https://h.example/mcp | X-Key: v1" T' >/dev/null
    assert_equals "mcp add -s user -t http api https://h.example/mcp/" "$(_adds)" "URL trimmed before the pipe"
    assert_equals "v1" "$(_cfg '.mcpServers.api.headers["X-Key"]')" "Header after a spaced pipe injected"

    # shellcheck disable=SC2016
    _use_mutant 's/http_url=\$(_trim "\${http_rest%%|\*}")/http_url="${http_rest%%|*}"/' || return
    _in_lib CLAUDE_MCP_AUTO_AUTH=false -- 'configure_mcp_list "api=https://h.example/mcp | X-Key: v1" T' >/dev/null
    assert_equals "mcp add -s user -t http api https://h.example/mcp /" "$(_adds)" "Mutant (URL untrimmed) is caught"
}

# Keys are trimmed, so `| authorization : x` writes a real authorization
# header; explicit-auth detection must see it too, or auto-auth would add a
# second Authorization carrying the Anthropic token.
test_list_http_spaced_explicit_auth_skips_auto_auth() {
    local entry='api=https://h.example/mcp| authorization : Bearer mine'
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    assert_equals "Bearer mine" "$(_cfg '.mcpServers.api.headers.authorization')" "Spaced explicit header kept"
    assert_equals "null" "$(_cfg '.mcpServers.api.headers.Authorization')" "No auto-auth header added"

    # shellcheck disable=SC2016
    _use_mutant 's/\[\[:space:]]\*Authorization\[\[:space:]]\*:/Authorization:/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    _assert_mutant_added api
    assert_equals "Bearer mine" "$(_cfg '.mcpServers.api.headers.authorization')" "Mutant run still injected the explicit header"
    # shellcheck disable=SC2016  # literal reference is the expected value
    assert_equals 'Bearer ${ANTHROPIC_AUTH_TOKEN}' "$(_cfg '.mcpServers.api.headers.Authorization')" \
        "Mutant (spaced explicit auth missed) is caught"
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
    assert_equals "mcp add -s user -t stdio widget-server -- npx -y @acme/widget-server" "$(_adds)" \
        "Mutant (objects not routed) is caught"

    _use_mutant "s/'.headers \/\/ empty'/'.nohdr \/\/ empty'/" || return
    _in_lib CLAUDE_MCP_AUTO_AUTH=false MCPS="$json" -- 'configure_mcp_list "$MCPS" T' >/dev/null
    _assert_mutant_added j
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
    _assert_mutant_added api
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
    _assert_mutant_added j
    assert_not_equals "$ref" "$(_cfg '.mcpServers.j.headers.Authorization')" "Mutant (no-headers branch) is caught"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[ "\$has_auth" = "false" \] &&/if false \&\&/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok OBJ="$hdrs" -- 'configure_mcp_from_json_object "$OBJ"' >/dev/null
    _assert_mutant_added j
    assert_equals "core" "$(_cfg '.mcpServers.j.headers["X-Team"]')" "Mutant run still injected X-Team"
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
    _assert_mutant_added j
    assert_not_equals "null" "$(_cfg '.mcpServers.j.headers.Authorization')" "Mutant (explicit auth ignored) is caught"

    # shellcheck disable=SC2016
    _use_mutant 's/if \[ "\${CLAUDE_MCP_AUTO_AUTH:-true}" != "false" \] &&$/if true \&\&/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN=tok CLAUDE_MCP_AUTO_AUTH=false OBJ="$bare" -- \
        'configure_mcp_from_json_object "$OBJ"' >/dev/null
    _assert_mutant_added j
    assert_not_equals "null" "$(_cfg '.mcpServers.j.headers.Authorization')" "Mutant (opt-out ignored) is caught"
}

# No ANTHROPIC_AUTH_TOKEN and no token file: none of the three auto-auth gates
# may write an Authorization header (#1999). The harness points the token file
# at a missing scratch path, so this holds even in a container whose real
# /dev/shm/anthropic-auth-token exists. CLAUDE_MCP_AUTO_AUTH is deliberately
# left at its default (on) so only the token check can close the gate.
test_auto_auth_needs_a_token() {
    local entry='api=https://h.example/mcp'
    local bare='{"name":"j","type":"http","url":"https://j.example/mcp"}'
    local hdrs='{"name":"j","type":"http","url":"https://j.example/mcp","headers":{"X-Team":"core"}}'
    _in_lib ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    _assert_mutant_added api
    assert_equals "null" "$(_cfg '.mcpServers.api.headers.Authorization')" "configure_mcp_list: no token, no header"

    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
    _in_lib OBJ="$bare" -- 'configure_mcp_from_json_object "$OBJ"' >/dev/null
    _assert_mutant_added j
    assert_equals "null" "$(_cfg '.mcpServers.j.headers.Authorization')" "JSON object without headers: no token, no header"

    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
    _in_lib OBJ="$hdrs" -- 'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_equals "core" "$(_cfg '.mcpServers.j.headers["X-Team"]')" "JSON object headers still injected"
    assert_equals "null" "$(_cfg '.mcpServers.j.headers.Authorization')" "JSON object with headers: no token, no header"

    # An empty token file is no token (-s, not -e).
    : >"$TEST_TEMP_DIR/empty-token"
    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
    _in_lib ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/empty-token" ENTRY="$entry" -- \
        'configure_mcp_list "$ENTRY" T' >/dev/null
    assert_equals "null" "$(_cfg '.mcpServers.api.headers.Authorization')" "Empty token file: no header"

    # Mutant: the helper always reports a token.
    # shellcheck disable=SC2016
    _use_mutant 's/\[ -n "\${ANTHROPIC_AUTH_TOKEN:-}" \] ||/true ||/' || return
    _in_lib ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    _assert_mutant_added api
    assert_not_equals "null" "$(_cfg '.mcpServers.api.headers.Authorization')" "Mutant (gate always open) is caught"

    _use_mutant 's/\[ -s "\${ANTHROPIC_AUTH_TOKEN_FILE/[ -e "${ANTHROPIC_AUTH_TOKEN_FILE/' || return
    _in_lib ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/empty-token" ENTRY="$entry" -- \
        'configure_mcp_list "$ENTRY" T' >/dev/null
    _assert_mutant_added api
    assert_not_equals "null" "$(_cfg '.mcpServers.api.headers.Authorization')" "Mutant (-e for -s) is caught"
}

# A non-empty token file named by ANTHROPIC_AUTH_TOKEN_FILE opens the gate with
# no env token, and its absence closes it: the override, not the hard-coded
# default path, decides (#1999).
test_auto_auth_token_file_override() {
    local entry='api=https://h.example/mcp' with without
    # shellcheck disable=SC2016  # literal reference is the expected value
    local ref='Bearer ${ANTHROPIC_AUTH_TOKEN}'
    printf 'sk-scratch' >"$TEST_TEMP_DIR/token"
    _in_lib ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" ENTRY="$entry" -- \
        'configure_mcp_list "$ENTRY" T' >/dev/null
    assert_equals "$ref" "$(_cfg '.mcpServers.api.headers.Authorization')" "Override file opens the gate"

    # Both configure_mcp_from_json_object call sites honour it too. With the
    # no-token cases above, a call site reverted to the hard-coded path fails
    # here on a host without /dev/shm/anthropic-auth-token and there on one with it.
    local bare='{"name":"j","type":"http","url":"https://j.example/mcp"}'
    local hdrs='{"name":"j","type":"http","url":"https://j.example/mcp","headers":{"X-Team":"core"}}'
    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
    _in_lib ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" OBJ="$bare" -- \
        'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_equals "$ref" "$(_cfg '.mcpServers.j.headers.Authorization')" "JSON object without headers: override opens the gate"
    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
    _in_lib ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" OBJ="$hdrs" -- \
        'configure_mcp_from_json_object "$OBJ"' >/dev/null
    assert_equals "core" "$(_cfg '.mcpServers.j.headers["X-Team"]')" "JSON object headers still injected"
    assert_equals "$ref" "$(_cfg '.mcpServers.j.headers.Authorization')" "JSON object with headers: override opens the gate"

    # The helper keeps the production default when the override is unset.
    # shellcheck disable=SC2016
    assert_contains "$(_in_lib -- 'declare -f _mcp_auth_token_available')" \
        '${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}' "Default token path unchanged"

    # Mutant: the helper ignores the override and reads the default path. The
    # contract is "override set -> header, override missing -> none"; the mutant
    # gives the same answer for both (header on a host with the real /dev/shm
    # file, none on one without), so the pair can never match the contract.
    # shellcheck disable=SC2016
    _use_mutant 's|"\${ANTHROPIC_AUTH_TOKEN_FILE:-/dev/shm/anthropic-auth-token}"|/dev/shm/anthropic-auth-token|' || return
    _in_lib ANTHROPIC_AUTH_TOKEN_FILE="$TEST_TEMP_DIR/token" ENTRY="$entry" -- \
        'configure_mcp_list "$ENTRY" T' >/dev/null
    _assert_mutant_added api
    with=$(_cfg '.mcpServers.api.headers.Authorization')
    command rm -f "$TEST_TEMP_DIR/home/.claude.json"
    _in_lib ENTRY="$entry" -- 'configure_mcp_list "$ENTRY" T' >/dev/null
    without=$(_cfg '.mcpServers.api.headers.Authorization')
    assert_not_equals "$ref|null" "$with|$without" "Mutant (override ignored) is caught"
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
    _assert_mutant_added figma-desktop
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

# The shared _trim lives in claude-trim-lib.sh beside each lib (#2008). Both
# libs that source it must fail loudly when it is missing — a silent miss would
# leave _trim undefined and every entry would fail at call time instead — and
# must honour the CLAUDE_TRIM_LIB override.
test_trim_lib_missing_fails_loud() {
    local lib rc out copy
    for lib in claude-mcp-lib.sh claude-plugin-lib.sh; do
        copy="$TEST_TEMP_DIR/lonely-$lib"
        command cp "$PROJECT_ROOT/lib/features/lib/claude/$lib" "$copy"
        rc=0
        out=$(command env -i BASH_ENV= PATH=/usr/bin:/bin \
            bash -c '. "$1" && declare -F _trim' _ "$copy" 2>&1) || rc=$?
        assert_equals "1" "$rc" "$lib without claude-trim-lib.sh: sourcing returns 1"
        assert_contains "$out" "required library not found: $TEST_TEMP_DIR/claude-trim-lib.sh" \
            "$lib names the missing sibling path"
        assert_contains "$out" "CLAUDE_TRIM_LIB" "$lib names the override variable"

        rc=0
        out=$(command env -i BASH_ENV= PATH=/usr/bin:/bin \
            CLAUDE_TRIM_LIB="$PROJECT_ROOT/lib/features/lib/claude/claude-trim-lib.sh" \
            bash -c '. "$1" && _trim "  a'"'"'b\\c  "' _ "$copy" 2>&1) || rc=$?
        assert_equals "0" "$rc" "$lib with CLAUDE_TRIM_LIB set: sources cleanly"
        assert_equals "a'b\\c" "$out" "$lib's _trim comes from the override and keeps quotes/backslashes"
    done
}

run_test test_auth_header_writes_reference_not_token "Auth header writes the env-var reference, never the token"
run_test test_auth_header_keeps_existing "Auth header leaves an explicit Authorization alone"
run_test test_inject_headers_parses_pipe_list "Header injection parses pipe-delimited pairs"
run_test test_inject_headers_empty_is_noop "Empty header string is a no-op"
run_test test_inject_headers_skips_segment_without_colon "Header injection skips a segment with no colon"
run_test test_inject_headers_skips_empty_key "Header injection skips an empty key"
run_test test_inject_headers_keeps_empty_value "Header injection writes an empty value"
run_test test_inject_headers_merges_into_existing "Header injection merges into existing config"
run_test test_inject_headers_preserves_quotes_and_backslashes "Header injection preserves quotes and backslashes"
run_test test_inject_headers_blank_segments_and_tabs "Header injection skips blank segments silently and trims tabs"
run_test test_inject_headers_trims_key_before_colon "Header injection trims whitespace before the colon"
run_test test_inject_headers_warns_on_quote_wrapped_value "Header injection warns on quote-wrapped values without echoing them"
run_test test_autodetect_opt_out "Forge auto-detect honours CLAUDE_AUTO_DETECT_MCPS=false"
run_test test_autodetect_missing_registry "Forge auto-detect skips when the registry is missing"
run_test test_autodetect_adds_both_forges_with_tokens "Forge auto-detect: github + gitlab remotes with tokens"
run_test test_autodetect_no_tokens_adds_nothing "Forge auto-detect: no token, no add"
run_test test_autodetect_gates_each_forge_on_its_own_token "Forge auto-detect: each forge gated on its own token"
run_test test_autodetect_op_refs_open_the_gate "Forge auto-detect: OP_*_TOKEN_REF alone opens the gate"
run_test test_autodetect_depth_bound "Forge auto-detect: scan stops at depth 4"
run_test test_autodetect_ignores_non_forge_remote "Forge auto-detect: non-forge remote ignored"

run_test test_list_registry_short_name "configure_mcp_list: registry short name"
run_test test_list_npx_passthrough "configure_mcp_list: unknown package passes through via npx"
run_test test_list_invalid_package_rejected "configure_mcp_list: invalid package name rejected"
run_test test_list_http_entry_headers_and_auto_auth "configure_mcp_list: HTTP entry, headers and auto-auth"
run_test test_list_http_explicit_auth_skips_auto_auth "configure_mcp_list: explicit Authorization skips auto-auth"
run_test test_list_http_invalid_name_rejected "configure_mcp_list: invalid HTTP name rejected"
run_test test_list_http_headers_keep_quotes "configure_mcp_list: header values keep quotes and backslashes"
run_test test_list_http_quote_wrapped_header_warns_once "configure_mcp_list: quote-wrapped header value warns once, value not echoed"
run_test test_list_trims_entry_whitespace "configure_mcp_list: entries trimmed of surrounding whitespace"
run_test test_list_unquotes_wrapped_entry "configure_mcp_list: one pair of wrapping quotes is dropped"
run_test test_list_unquotes_whole_list "configure_mcp_list: quotes wrapping the whole list are dropped"
run_test test_list_single_quoted_json_array "configure_mcp_list: single-quoted JSON array is parsed"
run_test test_list_http_url_trimmed_before_pipe "configure_mcp_list: URL trimmed before a spaced pipe"
run_test test_list_http_spaced_explicit_auth_skips_auto_auth "configure_mcp_list: spaced explicit authorization skips auto-auth"
run_test test_list_http_remote_plain_http_rejected "configure_mcp_list: non-localhost http:// rejected"
run_test test_list_http_loopback_lookalike_rejected "configure_mcp_list: loopback-lookalike http:// rejected"
run_test test_list_json_objects "configure_mcp_list: JSON array objects and strings"
run_test test_json_object_rejects_remote_http "configure_mcp_from_json_object: non-localhost http:// rejected"
run_test test_json_object_rejects_loopback_lookalike "configure_mcp_from_json_object: loopback-lookalike http:// rejected"
run_test test_list_http_auto_auth_opt_out "configure_mcp_list: CLAUDE_MCP_AUTO_AUTH=false suppresses auto-auth"
run_test test_json_object_auto_auth "configure_mcp_from_json_object: auto-auth on HTTP objects"
run_test test_json_object_auto_auth_suppressed "configure_mcp_from_json_object: explicit auth and opt-out suppress auto-auth"
run_test test_auto_auth_needs_a_token "Auto-auth: no token and no token file, no Authorization header"
run_test test_auto_auth_token_file_override "Auto-auth: ANTHROPIC_AUTH_TOKEN_FILE overrides the token path"
run_test test_install_default_reports_success "_install_default_mcp: reports add success"
run_test test_install_default_reports_failure "_install_default_mcp: reports add failure without aborting"
run_test test_install_default_figma_no_auto_auth "_install_default_mcp: figma-desktop never auto-auths"
run_test test_install_default_codegraph_gated_on_binary "_install_default_mcp: codegraph gated on its binary"
run_test test_configure_list_multiline "configure_mcp_list: a multi-line list keeps every entry (#2008)"
run_test test_configure_list_multiline_headers "configure_mcp_list: header lists use the first line only (#2008)"
run_test test_configure_list_stray_header_redacted "configure_mcp_list: stray header values stay out of the log (#2008)"
run_test test_configure_list_header_comma_tail "configure_mcp_list: the tail of a header value split at a comma is refused (#2025)"
run_test test_default_path_rejection_is_not_numbered "default MCP path: a rejected entry gets no misleading number (#2008)"
run_test test_trim_lib_missing_fails_loud "trim lib: missing sibling fails loud, CLAUDE_TRIM_LIB overrides (#2008)"

generate_report
