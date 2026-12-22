#!/usr/bin/env bash
# Behavioural tests for autodetect_forge_mcps in claude-mcp-lib.sh: opt-out,
# remote detection and token gating (#1997). Split out of
# test_claude_mcp_lib.sh (#2030).
# The harness (_in_lib, _adds, _cfg, _use_mutant, ...) lives in
# tests/lib/claude-mcp-lib-fixtures.sh.

set -euo pipefail

source "$(dirname "${BASH_SOURCE[0]}")/../../../../framework.sh"
init_test_framework
test_suite "claude-mcp-lib forge auto-detection (#1997)"

# shellcheck source=tests/lib/claude-mcp-lib-fixtures.sh
source "$PROJECT_ROOT/tests/lib/claude-mcp-lib-fixtures.sh"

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

run_test test_autodetect_opt_out "Forge auto-detect honours CLAUDE_AUTO_DETECT_MCPS=false"
run_test test_autodetect_missing_registry "Forge auto-detect skips when the registry is missing"
run_test test_autodetect_adds_both_forges_with_tokens "Forge auto-detect: github + gitlab remotes with tokens"
run_test test_autodetect_no_tokens_adds_nothing "Forge auto-detect: no token, no add"
run_test test_autodetect_gates_each_forge_on_its_own_token "Forge auto-detect: each forge gated on its own token"
run_test test_autodetect_op_refs_open_the_gate "Forge auto-detect: OP_*_TOKEN_REF alone opens the gate"
run_test test_autodetect_depth_bound "Forge auto-detect: scan stops at depth 4"
run_test test_autodetect_ignores_non_forge_remote "Forge auto-detect: non-forge remote ignored"

generate_report
